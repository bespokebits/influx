import Foundation
import GRDB
import Testing
@testable import InfluxKit

// A bookmark made through one account waits for Sammy until it is sent.
// Before each send the outbox asks whether it is still bookmarked; only the
// account it was made through can say no. Another account's copy of the
// same post, never bookmarked there, is no evidence either way.

private let t0 = Date(timeIntervalSince1970: 1_793_000_000)
private let sammyID = "sub42@example.com"
private let first = MastodonMapper.homeSource(accountID: "@first@example.social", colorIndex: 1)
private let firstList = Source(id: "mastodon:@first@example.social:list:9", kind: .mastodonList, accountID: "@first@example.social", title: "List", colorIndex: 1)
private let second = MastodonMapper.homeSource(accountID: "@second@example.social", colorIndex: 2)
private let rich = Source(id: "sammy:\(sammyID):https://example.com/feed.json", kind: .sammyFeed, accountID: sammyID, title: "Rich", url: "https://example.com/feed.json", colorIndex: 3, itemKind: .post)
private let key = "https://example.social/users/ada/statuses/1"

private func post(in source: Source, bookmarked: Bool) -> Item {
    Item(sourceID: source.id, remoteID: "1", kind: .post, mergeKey: key,
         authorName: "Ada", authorHandle: "@ada@example.social", body: "A post", url: "https://example.social/@ada/1",
         publishedAt: t0, fetchedAt: t0, viewer: Item.Viewer(bookmarked: bookmarked))
}

private func capture() -> SammyCapture {
    SammyCapture(key: key, kind: .post, title: "A post", from: "@ada on Mastodon", url: "https://example.social/@ada/1", bookmarkedAt: t0)
}

private final class Accepting: SammyInboxAccount, @unchecked Sendable {
    private let lock = NSLock()
    private var _sent: [SammyCapture] = []
    var sent: [SammyCapture] { lock.withLock { _sent } }
    func refusedToken() async -> String? { nil }
    func mayAddToInbox() async -> Bool { true }
    func sendCapture(_ capture: SammyCapture, now: Date) async -> SammyCaptureResult {
        lock.withLock { _sent.append(capture) }
        return .accepted
    }
}

@Suite struct SammyInboxOrigin {
    private func store() async throws -> InfluxStore {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [first, second], at: t0)
        // Only the second account has the post, never bookmarked there.
        try await store.insert([post(in: second, bookmarked: false)])
        return store
    }

    @Test func anotherAccountsCopyIsNoEvidence() async throws {
        let store = try await store()
        #expect(try await store.isBookmarked(mergeKey: key, kind: .post, origin: first.id) == nil)
        #expect(try await store.isBookmarked(mergeKey: key, kind: .post, origin: second.id) == false)
        // Unscoped, as before: any copy answers.
        #expect(try await store.isBookmarked(mergeKey: key, kind: .post) == false)
    }

    @Test func aBookmarkFromAThreadIsSentDespiteAnotherAccountsCopy() async throws {
        let store = try await store()
        try await store.setSammyInbox(sammyID, on: true, at: t0)
        let account = Accepting()
        let outbox = SammyInboxOutbox(store: store, account: { _ in account }, now: { t0 })
        let outcome = await outbox.bookmarked(.success(capture()), origin: first.id)
        #expect(outcome == .sent)
        #expect(account.sent.map(\.key) == [key])
    }

    @Test func theOriginatingAccountsUnbookmarkStillStopsIt() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [first, second], at: t0)
        try await store.insert([post(in: first, bookmarked: false)])
        try await store.setSammyInbox(sammyID, on: true, at: t0)
        let account = Accepting()
        let outbox = SammyInboxOutbox(store: store, account: { _ in account }, now: { t0 })
        let outcome = await outbox.bookmarked(.success(capture()), origin: first.id)
        #expect(outcome == .off)
        #expect(account.sent.isEmpty)
    }

    @Test func theOriginSurvivesInTheOutbox() async throws {
        let store = try await store()
        let queued = try await store.queueCapture(capture(), for: [sammyID], origin: first.id, at: t0)
        #expect(queued.map(\.originScope) == ["account:@first@example.social"])
        #expect(try await store.waitingCaptures().map(\.originScope) == ["account:@first@example.social"])
    }

    /// A bookmark already waiting when the app is updated has no origin. It
    /// keeps waiting, and any copy can still answer for it, as before.
    @Test func aBookmarkWaitingThroughTheUpdateIsKept() throws {
        let queue = try DatabaseQueue()
        try Schema.migrator.migrate(queue, upTo: "v37: bookmark list reads")
        try queue.write { db in
            try db.execute(sql: """
                INSERT INTO \(SammyOutboxEntry.databaseTableName) (key, accountID, kind, title, fromLabel, url, bookmarkedAt, queuedAt, status)
                VALUES (?, ?, 'post', 'A post', '@ada on Mastodon', 'https://example.social/@ada/1', ?, ?, 'waiting')
                """, arguments: [key, sammyID, t0, t0])
        }
        try Schema.migrator.migrate(queue)
        try queue.read { db in
            let waiting = try SammyOutboxEntry.fetchAll(db)
            #expect(waiting.map(\.key) == [key])
            #expect(waiting.first?.status == .waiting && waiting.first?.originScope == nil)
            #expect(try db.tableExists("bookmarkListRead"))
        }
    }

    @Test func sameAccountOtherSourceUnbookmarkStopsItEvenAfterListRemoved() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [first, firstList, second], at: t0)
        try await store.insert([post(in: first, bookmarked: false)])
        try await store.setSammyInbox(sammyID, on: true, at: t0)
        _ = try await store.queueCapture(capture(), for: [sammyID], origin: firstList.id, at: t0)
        // Remove the list source before retry; the resolved account scope still matches `first`.
        try await store.save(sources: [], removing: [firstList.id], at: t0)
        let account = Accepting()
        let outbox = SammyInboxOutbox(store: store, account: { _ in account }, now: { t0 })
        await outbox.run()
        #expect(account.sent.isEmpty)
        #expect(try await store.waitingCaptures().isEmpty)
    }

    @Test func localUnbookmarkOnAnotherAccountDoesNotCancelWaitingCapture() async throws {
        let store = try await store()
        try await store.setSammyInbox(sammyID, on: true, at: t0)
        _ = try await store.queueCapture(capture(), for: [sammyID], origin: first.id, at: t0)
        let account = Accepting()
        let outbox = SammyInboxOutbox(store: store, account: { _ in account }, now: { t0 })
        // Second account unbookmarks locally: must not cancel first account's waiting capture.
        await outbox.unbookmarked(key: key, origin: second.id)
        #expect(try await store.waitingCaptures().count == 1)
        await outbox.run()
        #expect(account.sent.map(\.key) == [key])
    }

    @Test func rebookmarkingFromSecondAccountUpdatesOriginScope() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [first, second], at: t0)
        try await store.insert([post(in: first, bookmarked: true)])
        try await store.setSammyInbox(sammyID, on: true, at: t0)
        _ = try await store.queueCapture(capture(), for: [sammyID], origin: first.id, at: t0)
        // Second account bookmarks in a thread while first's capture is still waiting.
        _ = try await store.queueCapture(capture(), for: [sammyID], origin: second.id, at: t0)
        // First account unbookmarks elsewhere; second account's bookmark keeps it alive.
        try await store.insert([post(in: first, bookmarked: false)])
        let account = Accepting()
        let outbox = SammyInboxOutbox(store: store, account: { _ in account }, now: { t0 })
        await outbox.run()
        #expect(account.sent.map(\.key) == [key])
    }

    @Test func staleOwnUnbookmarkDoesNotDropNativeThreadBookmark() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [first, rich], at: t0)
        _ = try await store.toggleOwnBookmark(mergeKey: key, at: t0)
        _ = try await store.toggleOwnBookmark(mergeKey: key, at: t0)
        #expect(try await store.isBookmarked(mergeKey: key, kind: .post, origin: first.id) == nil)
        #expect(try await store.isBookmarked(mergeKey: key, kind: .post, origin: rich.id) == false)
    }

    @Test func anotherAccountsFalseViewerDoesNotDropRichPostBookmark() async throws {
        let store = try InfluxStore.inMemory()
        try await store.save(sources: [rich, second], at: t0)
        try await store.insert([post(in: second, bookmarked: false)])
        #expect(try await store.isBookmarked(mergeKey: key, kind: .post, origin: rich.id) == nil)
    }
}
