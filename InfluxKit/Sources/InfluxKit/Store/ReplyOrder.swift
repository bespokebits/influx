import Foundation
import GRDB

/// Keeps replies after their parent posts in the oldest-first timeline
/// (influx-dev#362).
///
/// Multi-post threads published together (such as Threads via ActivityPub,
/// Mastodon thread composers, and Bluesky multi-post writes) often share a
/// timestamp to the second or millisecond. Without reply ordering,
/// `ORDER BY p.sortDate, i.mergeKey` breaks ties by `mergeKey`, which puts
/// non-monotonic URIs in opposite order roughly half the time, and a late
/// batch held below the line (`PlacementLine`) can lock an out-of-order
/// reply ahead of its parent.
///
/// Three small rules cover same-batch and cross-batch threads without
/// moving already-shown rows or inserting above the viewport (ADR 0041):
///
/// 1. Each batch is sorted topologically (parents before replies), keeping
///    the baseline `(placement, sourceID, remoteID)` order whenever there
///    is no reply edge.
/// 2. A reply whose parent is already placed at or after the reply's
///    candidate date (with the same boost state) is placed 1 ms after its
///    parent.
/// 3. A parent arriving after its reply was already stored with an equal or
///    slightly earlier date (within 60 s, matching boost state) asks for
///    1 ms before its earliest stored child, which `PlacementLine` allows
///    only when that stays below the reader's line.
///
/// A reply that names no parent this can find (no `replyToKey`, or one
/// matching nothing in the batch or the store) but answers its own author
/// is tied to that author's self-thread root: a post from the same source,
/// by the same author, published the same instant, that replies to no one
/// (`SelfThreadKey`). A feed's parent hint can be missing for one post of a
/// thread (influx-dev#484), and then the tie on time alone put the reply
/// above its root about half the time.
struct ReplyOrder {
    /// Minimum separation between a parent and a reply that would otherwise
    /// tie or invert, matching `PlacementLine`'s 1 ms spacing.
    static let step: TimeInterval = 0.001
    /// How far earlier than a parent's own time an already-stored child may
    /// sit and still pull the parent 1 ms ahead of it. Covers same-second
    /// timestamps and modest server clock skew without letting a wildly
    /// backdated reply pull a fresh post hours back.
    static let maxChildPullBack: TimeInterval = 60

    private struct Key: Hashable {
        var id: String
        /// Nil for unboosted originals; for boosts, the booster's identity
        /// (`boostedByID ?? boostedBy`) so independent boosts never reorder
        /// one another.
        var booster: String?
    }

    private struct ThreadRootKey: Hashable {
        var sourceID: String
        var actionRef: String
        var placement: Date
        var booster: String?
    }

    /// A self-thread root as a reply to its own author finds it: the same
    /// source, the same author (`normalizedHandle`), the same publish time.
    struct SelfThreadKey: Hashable {
        var sourceID: String
        var author: String
        var publishedAt: Date
        var booster: String?

        /// The key `item` is found by as a self-thread root, or nil when it
        /// replies to someone or isn't a post.
        static func root(_ item: Item) -> SelfThreadKey? {
            guard item.kind == .post, item.replyToHandle == nil, item.replyToKey == nil,
                  let author = ReplyOrder.normalizedHandle(item.authorHandle) else { return nil }
            return SelfThreadKey(sourceID: item.sourceID, author: author, publishedAt: item.publishedAt,
                                 booster: ReplyOrder.booster(of: item))
        }

        /// The key of the root `item` answers, when it is a post replying
        /// to its own author; nil otherwise.
        static func parent(of item: Item) -> SelfThreadKey? {
            guard item.kind == .post, let author = ReplyOrder.normalizedHandle(item.authorHandle),
                  ReplyOrder.normalizedHandle(item.replyToHandle) == author else { return nil }
            return SelfThreadKey(sourceID: item.sourceID, author: author, publishedAt: item.publishedAt,
                                 booster: ReplyOrder.booster(of: item))
        }
    }

    private let sources: [String: Source]
    /// Mastodon source IDs by lowercase instance host, loaded once on demand
    /// when a cross-batch Mastodon reply looks up its parent in the store.
    private var mastodonSourcesByHost: [String: [String]]?
    /// Positions placed or seen in this batch, keyed by every parent ID an
    /// item can be replied to under.
    private var placed: [Key: Date] = [:]
    /// Same-batch Sammy rich thread roots (same source, `thread:` ref, and
    /// timestamp, with no `replyToHandle`), for two-post threads when the
    /// feed carries only `replyTo.handle` and `thread.ref`.
    private var threadRoots: [ThreadRootKey: Date] = [:]
    /// Self-thread roots placed in this batch (`SelfThreadKey`).
    private var selfThreadRoots: [SelfThreadKey: Date] = [:]

    init(sources: [String: Source]) {
        self.sources = sources
    }

    /// The booster's identity (`boostedByID ?? boostedBy`), or nil for an
    /// unboosted original.
    static func booster(of item: Item) -> String? {
        guard item.boostedBy != nil else { return nil }
        return item.boostedByID ?? item.boostedBy
    }

    /// A handle as an author and a "Replying to" chip both name it: lower
    /// case, without a leading @. Nil for none.
    static func normalizedHandle(_ handle: String?) -> String? {
        guard var handle = handle?.lowercased() else { return nil }
        if handle.hasPrefix("@") { handle.removeFirst() }
        return handle.isEmpty ? nil : handle
    }

    /// Orders `items` with parents before their replies, falling back to
    /// `(placement, sourceID, remoteID)` whenever items are unrelated or a
    /// cycle occurs.
    static func sort(_ items: [Item], sources: [String: Source]) -> [Item] {
        let base = items.sorted { ($0.placement, $0.sourceID, $0.remoteID) < ($1.placement, $1.sourceID, $1.remoteID) }
        guard base.count > 1 else { return base }

        var indexByKey: [Key: Int] = [:]
        var rootByThread: [ThreadRootKey: Int] = [:]
        var rootBySelfThread: [SelfThreadKey: Int] = [:]
        for (index, item) in base.enumerated() {
            if let selfRoot = SelfThreadKey.root(item), rootBySelfThread[selfRoot] == nil {
                rootBySelfThread[selfRoot] = index
            }
            let booster = Self.booster(of: item)
            for id in parentKeys(of: item, sources: sources) {
                if indexByKey[Key(id: id, booster: booster)] == nil {
                    indexByKey[Key(id: id, booster: booster)] = index
                }
            }
            if item.replyToHandle == nil, item.replyToKey == nil, let ref = item.actionRef, ref.hasPrefix(SammyThreadRef.prefix) {
                let rootKey = ThreadRootKey(sourceID: item.sourceID, actionRef: ref, placement: item.placement, booster: booster)
                if rootByThread[rootKey] == nil {
                    rootByThread[rootKey] = index
                }
            }
        }

        var children = Array(repeating: [Int](), count: base.count)
        var indegree = Array(repeating: 0, count: base.count)
        var hasEdges = false
        for (index, item) in base.enumerated() {
            let booster = Self.booster(of: item)
            var parentIndex: Int?
            if let replyToKey = item.replyToKey {
                parentIndex = indexByKey[Key(id: replyToKey, booster: booster)]
            } else if item.replyToHandle != nil, let ref = item.actionRef, ref.hasPrefix(SammyThreadRef.prefix) {
                let rootKey = ThreadRootKey(sourceID: item.sourceID, actionRef: ref, placement: item.placement, booster: booster)
                parentIndex = rootByThread[rootKey]
            }
            if parentIndex == nil, let selfParent = SelfThreadKey.parent(of: item) {
                parentIndex = rootBySelfThread[selfParent]
            }
            guard let parentIndex, parentIndex != index, base[parentIndex].mergeKey != item.mergeKey else { continue }
            // Only order boosts of a thread when boosted together (within
            // `maxChildPullBack`); an earlier boost of a reply stays in
            // oldest-first order ahead of a much later boost of its parent.
            if booster != nil, base[parentIndex].placement.timeIntervalSince(item.placement) > maxChildPullBack {
                continue
            }
            children[parentIndex].append(index)
            indegree[index] += 1
            hasEdges = true
        }
        guard hasEdges else { return base }

        // Kahn's algorithm picking the earliest baseline index first, so
        // unrelated items stay in exact baseline order.
        var ready: [Int] = []
        ready.reserveCapacity(base.count)
        for index in base.indices where indegree[index] == 0 {
            ready.append(index)
        }
        var result: [Item] = []
        result.reserveCapacity(base.count)
        var emitted = Array(repeating: false, count: base.count)
        while !ready.isEmpty {
            let next = ready.removeFirst()
            emitted[next] = true
            result.append(base[next])
            for child in children[next] {
                indegree[child] -= 1
                if indegree[child] == 0 {
                    let pos = ready.firstIndex { $0 > child } ?? ready.endIndex
                    ready.insert(child, at: pos)
                }
            }
        }
        // Any cycle remaining falls back to baseline order.
        if result.count < base.count {
            for index in base.indices where !emitted[index] {
                result.append(base[index])
            }
        }
        return result
    }

    /// Notes that `item`'s row sits at `sortDate`, placed by a copy with
    /// booster identity `booster` (nil when unboosted).
    mutating func notePlaced(_ item: Item, at sortDate: Date, booster: String?) {
        for id in Self.parentKeys(of: item, sources: sources) {
            placed[Key(id: id, booster: booster)] = sortDate
        }
        if item.replyToHandle == nil, item.replyToKey == nil, let ref = item.actionRef, ref.hasPrefix(SammyThreadRef.prefix) {
            let rootKey = ThreadRootKey(sourceID: item.sourceID, actionRef: ref, placement: item.placement, booster: booster)
            threadRoots[rootKey] = sortDate
        }
        if let selfRoot = SelfThreadKey.root(item) {
            selfThreadRoots[selfRoot] = sortDate
        }
    }

    /// SQL predicate matching a placing item `pi`'s booster identity against
    /// `booster` (nil for unboosted originals).
    private static func boosterMatch(_ booster: String?) -> SQL {
        if let booster {
            return "pi.boostedBy IS NOT NULL AND COALESCE(pi.boostedByID, pi.boostedBy) = \(booster)"
        }
        return "pi.boostedBy IS NULL"
    }

    /// The date `item` asks for before `PlacementLine`: its own placement,
    /// or 1 ms before its earliest already-stored reply when a reply arrived
    /// first with an equal or slightly earlier date.
    func beforeStoredChild(for item: Item, _ db: Database) throws -> Date {
        guard item.kind == .post else { return item.placement }
        let keys = Self.parentKeys(of: item, sources: sources)
        guard !keys.isEmpty else { return item.placement }
        let match = Self.boosterMatch(Self.booster(of: item))
        let keyed = try Date.fetchOne(db, SQLRequest<Date>(literal: """
            SELECT MIN(p.sortDate)
            FROM item c
            JOIN timelinePosition p ON p.mergeKey = c.mergeKey
            LEFT JOIN item pi ON pi.id = p.itemID
            WHERE c.replyToKey IN \(keys)
              AND p.mergeKey != \(item.mergeKey)
              AND \(match)
              AND p.sortDate <= \(item.placement)
              AND p.sortDate >= \(item.placement.addingTimeInterval(-Self.maxChildPullBack))
            """))
        let earliest = try [keyed, storedSelfReply(to: item, match: match, db)].compactMap { $0 }.min()
        guard let earliest else { return item.placement }
        return earliest.addingTimeInterval(-Self.step)
    }

    /// The earliest stored self-reply that names no parent this can find,
    /// for `item` as its self-thread root, within the same window as a
    /// keyed child. Its author has no key to its root (see the type's
    /// note), so it is found by author, source and publish time.
    private func storedSelfReply(to item: Item, match: SQL, _ db: Database) throws -> Date? {
        guard let root = SelfThreadKey.root(item) else { return nil }
        let candidates = try Row.fetchAll(db, SQLRequest<Row>(literal: """
            SELECT p.sortDate, c.authorHandle, c.replyToHandle, c.replyToKey
            FROM item c
            JOIN timelinePosition p ON p.mergeKey = c.mergeKey
            LEFT JOIN item pi ON pi.id = p.itemID
            WHERE c.sourceID = \(item.sourceID)
              AND c.publishedAt = \(item.publishedAt)
              AND c.kind = 'post'
              AND c.replyToHandle IS NOT NULL
              AND c.mergeKey != \(item.mergeKey)
              AND \(match)
              AND p.sortDate <= \(item.placement)
              AND p.sortDate >= \(item.placement.addingTimeInterval(-Self.maxChildPullBack))
            """))
        var earliest: Date?
        for row in candidates {
            let author: String? = row["authorHandle"]
            let replyTo: String? = row["replyToHandle"]
            let key: String? = row["replyToKey"]
            guard Self.normalizedHandle(author) == root.author, Self.normalizedHandle(replyTo) == root.author else { continue }
            if let key, try parentExists(key, db) { continue }
            let date: Date = row["sortDate"]
            earliest = earliest.map { min($0, date) } ?? date
        }
        return earliest
    }

    /// Whether a post a reply names by `key` is stored, under any key a
    /// reply can use (`parentKeys`).
    private func parentExists(_ key: String, _ db: Database) throws -> Bool {
        if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM timelinePosition WHERE mergeKey = ?)", arguments: [key]) == true {
            return true
        }
        return try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM item WHERE postKey = ?)", arguments: [key]) == true
    }

    /// The stored `sortDate` of `item`'s parent when it has one in this
    /// batch or in the store with the same booster identity (and, for boosts,
    /// within `maxChildPullBack` of `placedAt`); nil otherwise.
    mutating func parentSortDate(for item: Item, placedAt: Date, _ db: Database) throws -> Date? {
        if let keyed = try keyedParentSortDate(for: item, placedAt: placedAt, db) {
            return keyed
        }
        guard let selfParent = SelfThreadKey.parent(of: item) else { return nil }
        if let key = item.replyToKey, try parentExists(key, db) { return nil }
        if let inBatch = selfThreadRoots[selfParent] {
            return inBatch
        }
        return try storedSelfThreadRoot(selfParent, for: item, db)
    }

    /// The stored `sortDate` of the self-thread root `key` names, for a
    /// reply that names no parent this can find.
    private func storedSelfThreadRoot(_ key: SelfThreadKey, for item: Item, _ db: Database) throws -> Date? {
        let match = Self.boosterMatch(key.booster)
        let candidates = try Row.fetchAll(db, SQLRequest<Row>(literal: """
            SELECT p.sortDate, r.authorHandle
            FROM item r
            JOIN timelinePosition p ON p.mergeKey = r.mergeKey
            LEFT JOIN item pi ON pi.id = p.itemID
            WHERE r.sourceID = \(key.sourceID)
              AND r.publishedAt = \(key.publishedAt)
              AND r.kind = 'post'
              AND r.replyToHandle IS NULL
              AND r.replyToKey IS NULL
              AND r.mergeKey != \(item.mergeKey)
              AND \(match)
            """))
        var latest: Date?
        for row in candidates {
            let author: String? = row["authorHandle"]
            guard Self.normalizedHandle(author) == key.author else { continue }
            let date: Date = row["sortDate"]
            latest = latest.map { max($0, date) } ?? date
        }
        return latest
    }

    private mutating func keyedParentSortDate(for item: Item, placedAt: Date, _ db: Database) throws -> Date? {
        let booster = Self.booster(of: item)
        let match = Self.boosterMatch(booster)
        func accept(_ date: Date?) -> Date? {
            guard let date else { return nil }
            if booster != nil, date.timeIntervalSince(placedAt) > Self.maxChildPullBack { return nil }
            return date
        }
        if let replyToKey = item.replyToKey {
            if let inBatch = placed[Key(id: replyToKey, booster: booster)] {
                return accept(inBatch)
            }
            if let (host, statusID) = Self.parseMastodonKey(replyToKey) {
                let sourceIDs = try mastodonSources(onHost: host, db)
                guard !sourceIDs.isEmpty else { return nil }
                if booster == nil {
                    return accept(try Date.fetchOne(db, SQLRequest<Date>(literal: """
                        SELECT p.sortDate
                        FROM item i
                        JOIN timelinePosition p ON p.mergeKey = i.mergeKey
                        LEFT JOIN item pi ON pi.id = p.itemID
                        WHERE i.sourceID IN \(sourceIDs)
                          AND i.remoteID = \(statusID)
                          AND i.mergeKey != \(item.mergeKey)
                          AND \(match)
                        LIMIT 1
                        """)))
                } else {
                    return accept(try Date.fetchOne(db, SQLRequest<Date>(literal: """
                        SELECT p.sortDate
                        FROM item i
                        JOIN timelinePosition p ON p.mergeKey = i.mergeKey
                        LEFT JOIN item pi ON pi.id = p.itemID
                        WHERE i.sourceID IN \(sourceIDs)
                          AND i.actionRef = \(statusID)
                          AND i.mergeKey != \(item.mergeKey)
                          AND \(match)
                        LIMIT 1
                        """)))
                }
            }
            if let direct = try Date.fetchOne(db, SQLRequest<Date>(literal: """
                SELECT p.sortDate
                FROM timelinePosition p
                LEFT JOIN item pi ON pi.id = p.itemID
                WHERE p.mergeKey = \(replyToKey)
                  AND p.mergeKey != \(item.mergeKey)
                  AND \(match)
                LIMIT 1
                """)) {
                return accept(direct)
            }
            // A bridged Bluesky parent can be filed under its fediverse
            // mergeKey with its `at://` URI kept in `postKey` (ADR 0014).
            return accept(try Date.fetchOne(db, SQLRequest<Date>(literal: """
                SELECT p.sortDate
                FROM item b
                JOIN timelinePosition p ON p.mergeKey = b.mergeKey
                LEFT JOIN item pi ON pi.id = p.itemID
                WHERE b.postKey = \(replyToKey)
                  AND p.mergeKey != \(item.mergeKey)
                  AND \(match)
                LIMIT 1
                """)))
        }
        if item.replyToHandle != nil, let ref = item.actionRef, ref.hasPrefix(SammyThreadRef.prefix) {
            let rootKey = ThreadRootKey(sourceID: item.sourceID, actionRef: ref, placement: item.placement, booster: booster)
            return accept(threadRoots[rootKey])
        }
        return nil
    }

    private mutating func mastodonSources(onHost host: String, _ db: Database) throws -> [String] {
        if mastodonSourcesByHost == nil {
            var grouped: [String: [String]] = [:]
            for source in try Source.fetchAll(db) {
                if let sourceHost = Self.mastodonHost(of: source) {
                    grouped[sourceHost, default: []].append(source.id)
                }
            }
            mastodonSourcesByHost = grouped
        }
        return mastodonSourcesByHost?[host] ?? []
    }

    /// Every key a reply can name `item` by: its merge key, its own bridged
    /// `postKey` when filed under another key, and its Mastodon instance
    /// status key when it came from Mastodon.
    static func parentKeys(of item: Item, sources: [String: Source]) -> [String] {
        var keys = [item.mergeKey]
        if let postKey = item.postKey, postKey != item.mergeKey {
            keys.append(postKey)
        }
        if let source = sources[item.sourceID], let host = mastodonHost(of: source),
           let mastodonKey = MastodonMapper.statusKey(instanceHost: host, statusID: item.actionRef ?? item.remoteID),
           !keys.contains(mastodonKey) {
            keys.append(mastodonKey)
        }
        return keys
    }

    static func mastodonHost(of source: Source) -> String? {
        guard source.kind == .mastodonHome || source.kind == .mastodonList else { return nil }
        guard let accountID = source.accountID, let at = accountID.lastIndex(of: "@") else { return nil }
        let host = accountID[accountID.index(after: at)...].lowercased()
        return host.isEmpty ? nil : host
    }

    static func parseMastodonKey(_ key: String) -> (host: String, statusID: String)? {
        let prefix = "mastodon:"
        guard key.hasPrefix(prefix) else { return nil }
        let rest = key.dropFirst(prefix.count)
        guard let colon = rest.lastIndex(of: ":") else { return nil }
        let host = String(rest[..<colon])
        let statusID = String(rest[rest.index(after: colon)...])
        guard !host.isEmpty, !statusID.isEmpty else { return nil }
        return (host, statusID)
    }
}
