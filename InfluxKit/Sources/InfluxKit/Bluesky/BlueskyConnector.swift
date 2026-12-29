import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// The Bluesky connector for one signed-in account: its Following feed and
/// the custom feeds it has saved, read through the account's PDS.
public struct BlueskyConnector: Connector {
    public let account: BlueskyAccount
    private let resolver: MediaResolver
    /// Bound catch-up and skipping pages with no visible entries.
    static let maxNewerPages = 10

    /// `resolver` sizes the images the app view gives no size for; by
    /// default it fetches with `http`.
    public init(account: BlueskyAccount, http: any HTTPClient = URLSession.shared, resolver: MediaResolver? = nil) {
        self.account = account
        self.resolver = resolver ?? MediaResolver(client: http)
    }

    public static func followingSourceID(did: String) -> String {
        "bluesky:\(did):following"
    }

    public static func feedSourceID(did: String, feed uri: String) -> String {
        "bluesky:\(did):feed:\(uri)"
    }

    /// The custom feed's `at://` URI, from its source ID.
    static func feedURI(_ source: Source) -> String? {
        guard let did = source.accountID else { return nil }
        let prefix = "bluesky:\(did):feed:"
        guard source.id.hasPrefix(prefix) else { return nil }
        return String(source.id.dropFirst(prefix.count))
    }

    public func handles(_ source: Source) -> Bool {
        (source.kind == .blueskyFollowing || source.kind == .blueskyFeed) && source.accountID == account.accountID
    }

    public func availableSources() async throws -> [Source] {
        let did = account.accountID
        let following = Source(id: Self.followingSourceID(did: did), kind: .blueskyFollowing, accountID: did, title: "Following", colorIndex: 0)
        let feeds = try await account.savedFeeds().map {
            Source(id: Self.feedSourceID(did: did, feed: $0.uri), kind: .blueskyFeed, accountID: did, title: $0.displayName, colorIndex: 0)
        }
        return [following] + feeds
    }

    /// `.older` follows the app view's own cursor. The app view can't page
    /// forward, so `.newer` reads the Following feed from the top until it
    /// reaches the newest post it fetched before (its cursor is that post's
    /// date), and reads a custom feed's first visible page.
    public func fetch(_ request: FetchRequest, from source: Source) async throws -> FetchedPage {
        let load: @Sendable (String?) async throws -> FeedPage
        switch source.kind {
        case .blueskyFollowing:
            load = { [account] in try await account.timeline(cursor: $0) }
        case .blueskyFeed:
            guard let uri = Self.feedURI(source) else { throw ConnectorError.notFound }
            load = { [account] in try await account.feed(uri, cursor: $0) }
        default:
            throw ConnectorError.unsupported
        }

        let ordered = source.kind == .blueskyFollowing
        let since = request.direction == .newer ? request.cursor.flatMap { ATDate.parse($0.rawValue) } : nil
        var cursor = request.direction == .older ? request.cursor?.rawValue : nil
        var visited = Set<String>()
        var all: [BlueskyMapping.Mapped] = []
        var older: Cursor?
        for _ in 0..<Self.maxNewerPages {
            if let cursor { visited.insert(cursor) }
            let page = try await load(cursor)
            let mapped = BlueskyMapping.mapped(page, sourceID: source.id, fetchedAt: request.now)
            // A ranked page can mix expired posts with muted recent ones.
            // Skip pages that would leave no row to start paging back from.
            if ordered || mapped.contains(where: {
                Refresher.keeps(.post, from: $0.item.retainedFrom, notBefore: request.notBefore, now: request.now)
            }) {
                all += mapped
            }
            older = nil
            guard let next = page.cursor, !next.isEmpty, !visited.contains(next) else { break }
            // Only Following is ordered. Hidden posts still count toward
            // retention, and a repost is dated when it was shared.
            let oldest = ordered ? Self.oldestDate(page, mapped) : nil
            if let oldest, oldest < request.notBefore { break }
            older = Cursor(rawValue: next)
            if ordered, let since {
                // Entries tied at the old cursor can straddle two pages.
                if let oldest, oldest < since { break }
            } else if !all.isEmpty {
                break
            }
            cursor = next
        }
        let items = await complete(all, request)
        if request.direction == .older { return FetchedPage(items: items, newer: nil, older: older) }
        // A deletion can leave a page older than the saved cursor.
        let newestDate = (all.map(\.item.sortDate) + [since].compactMap { $0 }).max()
        let newest = newestDate.map { $0 == since ? request.cursor : Cursor(rawValue: ATDate.format($0)) } ?? request.cursor
        return FetchedPage(items: items, newer: newest, older: older)
    }

    public var supportedActions: Set<ConnectorAction> { Set(ConnectorAction.allCases) }

    /// How many pages of bookmarks a fetch reads, 100 to a page. A longer
    /// list is read only that far, and counts as incomplete.
    static let maxBookmarkPages = 5

    public func bookmarks(for home: Source, now: Date, storedRemoteIDs: Set<String>) async throws -> BookmarkList {
        var mapped: [BlueskyMapping.Mapped] = []
        var cursor: String?
        var isComplete = false
        for _ in 0..<Self.maxBookmarkPages {
            let page = try await account.bookmarks(cursor: cursor)
            mapped += page.posts.compactMap { BlueskyMapping.mapped($0, sourceID: home.id, fetchedAt: now) }
            guard let next = page.cursor else {
                isComplete = true
                break
            }
            cursor = next
        }
        let request = FetchRequest(direction: .newer, cursor: nil, notBefore: .distantPast, now: now, storedRemoteIDs: storedRemoteIDs)
        return BookmarkList(items: await complete(mapped, request), isComplete: isComplete)
    }

    static let likes = "app.bsky.feed.like"
    static let reposts = "app.bsky.feed.repost"

    /// Likes and boosts are records in the reader's repository: making one
    /// keeps its URI in the viewer state, and undoing deletes it.
    /// Bookmarks are kept by the app view.
    public func perform(_ action: ConnectorAction, on item: ItemReference) async throws -> Item.Viewer {
        guard let post = BlueskyMapping.ActionRef(item.actionRef) else { throw ConnectorError.notFound }
        var viewer = item.viewer ?? Item.Viewer()
        let subject: [String: any Sendable] = ["subject": ["uri": post.uri, "cid": post.cid]]
        switch action {
        case .like:
            viewer.likeRef = try await account.createRecord(collection: Self.likes, record: subject).uri
        case .boost:
            viewer.boostRef = try await account.createRecord(collection: Self.reposts, record: subject).uri
        case .unlike:
            if let like = try await ownRecord(viewer.likeRef, of: post, \.like) {
                try await account.deleteRecord(like, collection: Self.likes)
            }
        case .unboost:
            if let repost = try await ownRecord(viewer.boostRef, of: post, \.repost) {
                try await account.deleteRecord(repost, collection: Self.reposts)
            }
        case .bookmark:
            try await account.bookmark(uri: post.uri, cid: post.cid)
        case .unbookmark:
            try await account.removeBookmark(uri: post.uri)
        }
        return viewer.applying(action)
    }

    public func viewer(of item: ItemReference) async throws -> Item.Viewer {
        guard let post = BlueskyMapping.ActionRef(item.actionRef) else { throw ConnectorError.notFound }
        return BlueskyMapping.viewer(try await account.viewer(ofPost: post.uri))
    }

    /// The reader's like or repost of `post`: the one stored, or, when
    /// nothing was stored, the one the app view knows of; nil when there
    /// is none, so there is nothing to undo.
    private func ownRecord(_ stored: String?, of post: BlueskyMapping.ActionRef, _ field: KeyPath<ViewerState, String?>) async throws -> String? {
        if let stored { return stored }
        return try await account.viewer(ofPost: post.uri)?[keyPath: field]
    }

    public func offersThread(of item: ItemReference) -> Bool { true }

    /// The post's thread from the app view: the chain of posts it answers,
    /// and replies a few levels deep.
    public func thread(of item: ItemReference) async throws -> PostThread {
        guard let ref = BlueskyMapping.ActionRef(item.actionRef) else { throw ConnectorError.notFound }
        guard case .post(let view, let parent, let children) = try await account.postThread(ref.uri).thread else {
            throw ConnectorError.notFound
        }
        let now = Date()
        var ancestors: [PostView] = []
        var above = parent
        while case .post(let view, let next, _)? = above {
            ancestors.insert(view, at: 0)
            above = next
        }
        var replies: [(PostView, Int)] = []
        func walk(_ nodes: [ThreadNode], depth: Int) {
            for case .post(let view, _, let children) in nodes {
                replies.append((view, depth))
                walk(children, depth: depth + 1)
            }
        }
        walk(children, depth: 1)

        let all = ancestors.map { ($0, 0) } + [(view, 0)] + replies
        let mapped = all.map { view, _ in
            // The thread view shows a card's title and never its picture,
            // so its size isn't looked up.
            var entry = BlueskyMapping.mapped(view, sourceID: item.sourceID, fetchedAt: now)
            entry?.lookups.cardImage = nil
            return entry
        }
        let opened = ancestors.count
        let completed = await withTaskGroup(of: (Int, Item?).self) { group in
            for (index, entry) in mapped.enumerated() {
                group.addTask { [resolver] in
                    guard let entry, !entry.lookups.isEmpty else { return (index, entry?.item) }
                    let isOpened = index == opened
                    let completed = await withDeadline(isOpened ? MediaResolver.timeout : MediaResolver.threadTimeout) {
                        await BlueskyMapping.completing(entry, with: resolver)
                    }
                    return (index, completed ?? entry.item)
                }
            }
            var items = [Item?](repeating: nil, count: all.count)
            for await (index, item) in group { items[index] = item }
            return items
        }
        guard let post = completed[ancestors.count] else { throw ConnectorError.notFound }
        return PostThread(
            ancestors: completed[..<ancestors.count].compactMap { $0 },
            post: post,
            replies: zip(completed[(ancestors.count + 1)...], replies).compactMap { item, reply in
                item.map { PostThread.Reply(item: $0, depth: reply.1) }
            }
        )
    }

    /// The items with their lookups done, in order. The store keeps its
    /// first copy of an item, so one it already has needs none.
    private func complete(_ mapped: [BlueskyMapping.Mapped], _ request: FetchRequest) async -> [Item] {
        await withTaskGroup(of: (Int, Item).self) { group in
            for (index, entry) in mapped.enumerated() {
                if entry.lookups.isEmpty || request.storedRemoteIDs.contains(entry.item.remoteID) {
                    group.addTask { (index, entry.item) }
                } else {
                    group.addTask { [resolver] in (index, await BlueskyMapping.completing(entry, with: resolver)) }
                }
            }
            var completed: [(Int, Item)] = []
            for await entry in group { completed.append(entry) }
            return completed.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    private static func oldestDate(_ page: FeedPage, _ mapped: [BlueskyMapping.Mapped]) -> Date? {
        if page.feed.count == mapped.count { return mapped.map(\.item.sortDate).min() }
        return page.feed.compactMap { entry in
            if case .repost(_, _, let date) = entry.reason, let reposted = ATDate.parse(date) { return reposted }
            return ATDate.parse(entry.post.indexedAt)
        }.min()
    }
}

extension BlueskyConnector: ReplyConnector {
    public func replyOptions(for item: ItemReference) async throws -> ReplyOptions {
        guard let ref = BlueskyMapping.ActionRef(item.actionRef),
              case .post(let view, _, _) = try await account.postThread(ref.uri).thread,
              view.uri == ref.uri else { throw ConnectorError.notFound }
        let parent = ["uri": view.uri, "cid": view.cid]
        var root = parent
        if let reply = view.record.reply {
            guard let first = reply.root, let cid = first.cid else { throw ConnectorError.badResponse("missing thread root") }
            root = ["uri": first.uri, "cid": cid]
        }
        let name = await account.session.identity.handle.map { "@" + $0 } ?? account.accountID
        return ReplyOptions(account: name, limit: 300, visibilities: [], initialVisibility: nil,
                            parent: parent, root: root, mention: ("@" + view.author.handle, view.author.did))
    }

    public func reply(to item: ItemReference, text: String, options: ReplyOptions, visibility: ReplyVisibility?, draft: ReplyDraftID) async throws {
        guard let ref = BlueskyMapping.ActionRef(item.actionRef), let parent = options.parent, parent["uri"] == ref.uri,
              let root = options.root, text.utf8.count <= 3000, options.remaining(text) >= 0,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw ConnectorError.badResponse("invalid reply") }
        var record: [String: any Sendable] = ["text": text, "reply": ["parent": parent, "root": root]]
        if let mention = options.mention, text.hasPrefix(mention.handle + " ") {
            let facet: [String: any Sendable] = [
                "index": ["byteStart": 0, "byteEnd": mention.handle.utf8.count],
                "features": [["$type": "app.bsky.richtext.facet#mention", "did": mention.did]],
            ]
            record["facets"] = [facet]
        }
        do {
            _ = try await account.createRecord(collection: "app.bsky.feed.post", record: record, key: draft.recordKey)
        } catch {
            guard await account.hasReply(key: draft.recordKey, text: text, parent: parent, root: root) else { throw error }
        }
    }
}

extension BlueskyConnector: ModerationConnector {
    public var moderators: String { "Bluesky" }

    public func report(_ item: ItemReference, reason: ReportReason, note: String) async throws {
        guard let post = BlueskyMapping.ActionRef(item.actionRef) else { throw ConnectorError.notFound }
        let type = switch reason {
        case .spam: "reasonSpam"
        case .harassment: "reasonRude"
        case .adult: "reasonSexual"
        case .illegal: "reasonViolation"
        case .other: "reasonOther"
        }
        try await account.report(uri: post.uri, cid: post.cid, reasonType: "com.atproto.moderation.defs#\(type)",
                                 reason: reason.comment(with: note))
    }

    public func mute(authorOf item: ItemReference) async throws {
        try await account.mute(try Self.author(of: item))
    }

    public func block(authorOf item: ItemReference) async throws {
        _ = try await account.createRecord(collection: "app.bsky.graph.block", record: ["subject": try Self.author(of: item)])
    }

    /// The DID whose repository holds the post: its author's, never a
    /// booster's (`Item.actionRef`).
    static func author(of item: ItemReference) throws -> String {
        guard let post = BlueskyMapping.ActionRef(item.actionRef), post.uri.hasPrefix("at://did:") else { throw ConnectorError.notFound }
        return String(post.uri.dropFirst("at://".count).prefix { $0 != "/" })
    }
}
