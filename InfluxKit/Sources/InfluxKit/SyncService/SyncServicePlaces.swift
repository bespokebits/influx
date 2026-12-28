import Foundation

/// Carries the reader's places through Influx Sync, the second carrier
/// beside iCloud (ADR 0053): each view's reading place and last-read
/// marker, sealed with the key the reader's devices share
/// (`SyncServicePlaceKeys`), so the server holds only what it can't read.
///
/// A pass reads the places the server changed after this device's cursor
/// (`GET /v1/places`) and merges them by the rules iCloud's records go by
/// (`SyncMerge`); then it sends what waits here (`PUT /v1/places`), and
/// merges what the server sent back for a save it refused, a few rounds at
/// most, as `SyncCoordinator` does for iCloud. One pass runs at a time: a
/// pass asked for while one runs gets one more after it, however many are
/// asked for.
///
/// It serves the reader the server serves feeds to: a refusal for want of
/// a subscription stops it until it is time to ask again
/// (`SyncServiceSubscription`), and iCloud carries places meanwhile.
public actor SyncServicePlaces {
    public nonisolated let store: InfluxStore
    public nonisolated let client: SyncServiceClient
    public nonisolated let subscription: SyncServiceSubscription
    public nonisolated let keys: SyncServicePlaceKeys
    private let maxRounds: Int
    private let maxPages: Int
    private let now: @Sendable () -> Date

    private var requested = 0
    private var covered = 0
    private var running: Task<Void, any Error>?

    public init(store: InfluxStore, client: SyncServiceClient, keys: SyncServicePlaceKeys,
                subscription: SyncServiceSubscription? = nil, maxRounds: Int = 4, maxPages: Int = 50,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.store = store
        self.client = client
        self.keys = keys
        self.subscription = subscription ?? SyncServiceSubscription(client: client, now: now)
        self.maxRounds = maxRounds
        self.maxPages = maxPages
        self.now = now
    }

    /// Reads the server's places and sends this device's. While a pass is
    /// under way this waits for it and then for one more, which starts
    /// after this was asked.
    public func sync() async throws {
        requested += 1
        let mine = requested
        while covered < mine {
            if let running {
                _ = try? await running.value
                continue
            }
            let covering = requested
            let task = Task { try await self.pass(covering: covering) }
            running = task
            try await task.value
        }
    }

    /// Stops carrying places: the device signed out. What the carrier knew
    /// is forgotten; the places stay, and iCloud carries them.
    public func stop() async throws {
        try await store.stopSyncServiceCarrier(at: now())
    }

    private func pass(covering: Int) async throws {
        defer { running = nil }
        try await onePass()
        covered = max(covered, covering)
    }

    private func onePass() async throws {
        guard try await store.premiumEnabled() else { return }
        guard let session = await client.sessions.session() else { throw SyncServiceError.signedOut }
        guard await subscription.allowsServedFeeds() else {
            throw SyncServiceError.refused(status: 403, code: SyncServiceErrorCode.subscriptionRequired.rawValue)
        }
        let key = try keys.key()
        try await store.startSyncServiceCarrier(server: client.server.absoluteString, readerID: session.readerID,
                                                keyID: key.id, at: now())
        do {
            try await fetch(as: session, key: key)
            for _ in 0..<maxRounds {
                guard try await send(as: session, key: key) else { break }
            }
            await subscription.noteServed()
        } catch let error as SyncServiceError where error.isSubscriptionRequired {
            await subscription.noteRefused()
            throw error
        }
    }

    // MARK: Reading

    private func fetch(as session: SyncServiceSession, key: SyncServicePlaceKey) async throws {
        var cursor = try await store.syncServiceCarrierCursor()
        var names: [String: String]?
        for _ in 0..<maxPages {
            try Task.checkCancellation()
            let page = try await client.places(after: cursor, as: session)
            try await stillSignedIn(as: session)
            if names == nil, !page.places.isEmpty || !page.deleted.isEmpty { names = try await namesByID(key) }
            let opened = open(page.places, key: key, names: names ?? [:])
            let deletions = page.deleted.compactMap { names?[$0] }
            _ = try await store.mergeSyncServiceRecords(opened.records, deletions: deletions, cursor: page.next, at: now())
            try await keepTags(of: opened.unopened, failures: opened.failures)
            if page.places.isEmpty && page.deleted.isEmpty || page.next == cursor { break }
            cursor = page.next
        }
    }

    // MARK: Sending

    /// Sends what waits; returns whether there is more to send.
    private func send(as session: SyncServiceSession, key: SyncServicePlaceKey) async throws -> Bool {
        let outgoing = try await store.syncServiceOutgoing(at: now())
        guard !outgoing.saving.isEmpty || !outgoing.deleting.isEmpty else { return false }
        var byID: [String: (name: String, version: Int64)] = [:]
        var saves: [SealedPlaceSave] = []
        var tooLarge: [(name: String, version: Int64)] = []
        for record in outgoing.saving {
            let sealed = try SyncServicePlaceSeal.seal(record.record, key: key, cipher: keys.cipher)
            // The server refuses the whole request over one envelope too
            // large, so such a record stays with iCloud.
            guard sealed.sealed.count <= SyncServiceContract.PlaceLimit.sealedBytes else {
                tooLarge.append((record.record.name, record.version))
                continue
            }
            byID[sealed.id] = (record.record.name, record.version)
            saves.append(SealedPlaceSave(id: sealed.id, sealed: sealed.sealed, tag: record.systemFields.map { String(decoding: $0, as: UTF8.self) }))
        }
        try await store.leaveToICloud(tooLarge, at: now())
        var deletes: [String] = []
        for deletion in outgoing.deleting {
            let id = key.placeID(for: deletion.name)
            byID[id] = deletion
            deletes.append(id)
        }
        var more = false
        let limit = SyncServiceContract.PlaceLimit.changes
        var start = 0
        while start < saves.count + deletes.count {
            // The server checks the quota after each request. Make room
            // first so a rejected save can't strand the deletes behind it.
            let deleteSlice = Array(deletes.dropFirst(start).prefix(limit))
            let saveSlice = Array(saves.dropFirst(max(0, start - deletes.count)).prefix(limit - deleteSlice.count))
            start += saveSlice.count + deleteSlice.count
            let answer = try await client.putPlaces(SealedPlaceChanges(save: saveSlice, delete: deleteSlice), as: session)
            try await stillSignedIn(as: session)
            let saved = answer.saved.compactMap { saved in
                byID[saved.id].map { SavedSyncRecord(name: $0.name, version: $0.version, systemFields: Data(saved.tag.utf8)) }
            }
            let names = byID.mapValues(\.name)
            let opened = open(answer.conflicts, key: key, names: names)
            let unknown = answer.unknown.compactMap { names[$0] }
            var advance: SyncServiceWork.Advance?
            if let cursors = answer.advance, deleteSlice.isEmpty, !saveSlice.isEmpty,
               answer.conflicts.isEmpty, answer.deleted.isEmpty, answer.unknown.isEmpty,
               saved.count == saveSlice.count, answer.saved.count == saveSlice.count,
               answer.saved.allSatisfy({ !$0.tag.isEmpty }),
               Set(answer.saved.map(\.id)) == Set(saveSlice.map(\.id)) {
                let expected = SyncServiceCarrierState(server: client.server.absoluteString, readerID: session.readerID,
                                                       keyID: key.id, cursor: cursors.previous)
                advance = .init(expected: expected, next: cursors.next)
            }
            let merged = try await store.applySyncServiceAnswer(
                saved: saved, deleted: answer.deleted.compactMap { names[$0] }, unknown: unknown,
                conflicts: opened.records, advance: advance, at: now())
            try await keepTags(of: opened.unopened, failures: opened.failures)
            more = more || !merged.toSend.isEmpty || !unknown.isEmpty || !opened.unopened.isEmpty
        }
        return more
    }

    // MARK: Opening

    private struct Opened {
        var records: [FetchedSyncRecord] = []
        /// Records of this device's views it couldn't open, by name, with
        /// the server's tag: sealed with another key, or damaged.
        var unopened: [String: Data] = [:]
        var failures: [SyncServicePlaceSeal.Failure: Int] = [:]
    }

    private func open(_ places: [SealedPlace], key: SyncServicePlaceKey, names: [String: String]) -> Opened {
        var opened = Opened()
        for place in places {
            do {
                let record = try SyncServicePlaceSeal.open(place.sealed, id: place.id, key: key, cipher: keys.cipher)
                opened.records.append(FetchedSyncRecord(record: record, systemFields: Data(place.tag.utf8)))
            } catch {
                let failure = error as? SyncServicePlaceSeal.Failure ?? .unopenable
                opened.failures[failure, default: 0] += 1
                if let name = names[place.id] { opened.unopened[name] = Data(place.tag.utf8) }
            }
        }
        return opened
    }

    /// A place this device couldn't open is left as it is here; iCloud
    /// carries it. Its tag is kept, so the place here, when it changes,
    /// takes its ID on the server instead of being refused each time.
    private func keepTags(of unopened: [String: Data], failures: [SyncServicePlaceSeal.Failure: Int]) async throws {
        guard !failures.isEmpty else { return }
        try await store.keepSyncServiceTags(unopened, at: now())
        let counts = failures.sorted { "\($0.key)" < "\($1.key)" }.map { "\($0.value) \($0.key)" }.joined(separator: ", ")
        await store.noteSyncService("Influx Premium: couldn't open \(counts); iCloud carries them", at: now())
    }

    /// The name of every record this device knows, by its ID on the server.
    private func namesByID(_ key: SyncServicePlaceKey) async throws -> [String: String] {
        var names: [String: String] = [:]
        for name in try await store.syncServiceRecordNames() {
            names[key.placeID(for: name)] = name
        }
        return names
    }

    /// Nothing that came back is kept once the device has signed out, or
    /// in as another reader, while a request was under way.
    private func stillSignedIn(as session: SyncServiceSession) async throws {
        guard await client.sessions.session()?.readerID == session.readerID else { throw SyncServiceError.signedOut }
    }
}
