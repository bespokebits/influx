import Foundation

/// A made-up library read from a folder: `feed.json` and the pictures it
/// names. `SeedFeed` makes thousands of rows for tests; this holds a few
/// written by hand, for pictures of the app that show nobody's real posts.
///
/// Every time in the file is in minutes before `now`, so the rows are always
/// from this morning. A picture is named by its file and reaches the app as
/// `seed:<file>`, which `data(for:)` reads back.
public struct SampleFolder: Sendable {
    public let url: URL
    private let library: Library

    public init(_ url: URL) throws {
        self.url = url
        library = try JSONDecoder().decode(Library.self, from: Data(contentsOf: url.appendingPathComponent("feed.json")))
    }

    /// The last 9:41 in the morning: the time Apple's own pictures show.
    public static func morning(before date: Date = Date(), calendar: Calendar = .current) -> Date {
        let today = calendar.date(bySettingHour: 9, minute: 41, second: 0, of: date) ?? date
        return today <= date ? today : calendar.date(byAdding: .day, value: -1, to: today) ?? date
    }

    /// Writes the sources, views, posts and articles into `store`. The
    /// place is set first, so the timeline opens there and never moves to
    /// it afterwards.
    public func load(into store: InfluxStore, now: Date = SampleFolder.morning()) async throws {
        try await store.save(sources: library.sources)
        for (index, view) in (library.views ?? []).enumerated() {
            try await store.save(view: SavedView(id: view.id, name: view.name, sourceIDs: view.sources, sortIndex: index, updatedAt: now))
        }
        let items = library.posts.map { item($0, now: now) }
        for (post, item) in zip(library.posts, items) {
            guard let blocks = post.article, let page = item.url.flatMap(URL.init(string:)) else { continue }
            // Kept as a page already read, so opening it asks no network.
            let article = ReaderArticle(paragraphs: blocks.map(\.paragraph), published: item.publishedAt)
            try await store.saveReaderArticle(article, at: page, now: now)
        }
        if let place = zip(library.posts, items).first(where: { $0.0.id == library.place })?.1 {
            _ = try await store.moveLastReadMarker(viewID: SavedView.allID, to: (place.sortDate, place.mergeKey), at: now)
        }
        try await store.insert(items)
    }

    /// The post and its replies, for a post the file has.
    public func thread(of reference: ItemReference, now: Date = SampleFolder.morning()) -> PostThread? {
        guard let post = library.posts.first(where: { $0.id == reference.remoteID && $0.source == reference.sourceID }) else { return nil }
        var focus = item(post, now: now)
        focus.viewer = reference.viewer ?? focus.viewer
        let replies = (post.replies ?? []).map { PostThread.Reply(item: item($0, in: post.source, now: now), depth: $0.depth ?? 1) }
        return PostThread(ancestors: [], post: focus, replies: replies)
    }

    /// The bytes of a `seed:` picture; nil for one the folder doesn't have,
    /// and for any name that isn't a plain file name.
    public func data(for reference: String) -> Data? {
        guard reference.hasPrefix(Self.scheme) else { return nil }
        let file = String(reference.dropFirst(Self.scheme.count))
        guard !file.isEmpty, !file.contains("/"), !file.hasPrefix(".") else { return nil }
        return try? Data(contentsOf: url.appendingPathComponent(file))
    }

    private static let scheme = "seed:"

    private func item(_ post: Post, in source: String? = nil, now: Date) -> Item {
        let sourceID = post.source ?? source ?? ""
        let feed = library.sources.first { $0.id == sourceID }
        let isArticle = feed?.kind == .rss
        let host = feed?.url.flatMap(URL.init(string:))?.host ?? "influx.example"
        let address = "https://\(host)/\(post.id)"
        func date(_ minutesAgo: Double) -> Date { now.addingTimeInterval(-minutesAgo * 60) }
        let written = date(post.minutesAgo)
        // A feed's icon is every article's picture.
        let avatar = post.avatar ?? (isArticle ? "\(sourceID.dropFirst(Self.scheme.count)).webp" : nil)
        return Item(
            sourceID: sourceID, remoteID: post.id, kind: isArticle ? .article : .post, mergeKey: address,
            authorName: post.author ?? feed?.title ?? "", authorHandle: post.handle ?? (isArticle ? host : ""),
            authorAvatar: avatar.map { Self.scheme + $0 }, title: post.title, body: post.body, url: address,
            publishedAt: written, fetchedAt: now, sortDate: post.boostedMinutesAgo.map(date) ?? written,
            boostedBy: post.boostedBy, boostedByAvatar: post.boostedByAvatar.map { Self.scheme + $0 },
            media: (post.pictures ?? []).compactMap(\.media),
            viewer: isArticle ? nil : Item.Viewer(liked: post.liked ?? false, bookmarked: post.bookmarked ?? false),
            contentWarning: post.warning.map { Item.ContentWarning(reason: $0, coversText: true) }
        )
    }

    // MARK: The file

    private struct Library: Decodable, Sendable {
        var sources: [Source]
        var views: [View]?
        /// The post the reader stopped at.
        var place: String?
        /// Oldest first or not: their times decide.
        var posts: [Post]
    }

    private struct View: Decodable, Sendable {
        var id: String
        var name: String
        var sources: [String]
    }

    private struct Post: Decodable, Sendable {
        var id: String
        /// Left out on a reply, which is from its post's source.
        var source: String?
        var minutesAgo: Double
        var author: String?
        var handle: String?
        var avatar: String?
        var title: String?
        var body: String
        var pictures: [Picture]?
        var boostedBy: String?
        var boostedByAvatar: String?
        var boostedMinutesAgo: Double?
        var liked: Bool?
        var bookmarked: Bool?
        /// What it is covered for, as a post marked adult is.
        var warning: String?
        var article: [Block]?
        var replies: [Post]?
        /// A reply's own depth: 1 answers the post.
        var depth: Int?
    }

    private struct Picture: Decodable, Sendable {
        var file: String
        var width: Int
        var height: Int
        var alt: String?

        var media: Item.Media? {
            Item.Media(kind: .image, url: SampleFolder.scheme + file, width: width, height: height, altText: alt)
        }
    }

    private struct Block: Decodable, Sendable {
        var kind: ReaderArticle.Paragraph.Kind?
        var text: String?
        var file: String?
        var width: Int?
        var height: Int?
        var alt: String?

        var paragraph: ReaderArticle.Paragraph {
            let image = file.map { ReaderArticle.Image(url: SampleFolder.scheme + $0, width: width, height: height, alt: alt) }
            return ReaderArticle.Paragraph(text: text ?? "", links: [], kind: kind, image: image)
        }
    }
}
