import Foundation
import GRDB

/// One row of the timeline: everything row layout needs, and nothing else.
/// A merged post is one row, whichever source saw it first.
public struct TimelineRow: Sendable, Hashable, Identifiable {
    /// The local ID of the item the row is shown from.
    public let id: Int64
    public let kind: Item.Kind
    /// What the row stands for on every device; last-read markers and read
    /// state refer to it.
    public let mergeKey: String
    public let sourceID: String
    public let sourceTitle: String
    public let colorIndex: Int
    public let authorName: String
    public let authorHandle: String
    public let title: String?
    public let body: String
    public let url: String?
    public let publishedAt: Date
    /// Where the row sits: fixed when its merge group was first stored, and
    /// never moved after.
    public let sortDate: Date
    /// Everyone who boosted it, earliest boost first.
    public let boostedBy: [String]
    public let replyToHandle: String?
    public let linkCard: Item.LinkCard?
    /// The post's images and videos, each with its pixel size.
    public let media: [Item.Media]
    /// Nil too when the reader hid the quoted author (`TimelineFilter`).
    public internal(set) var quote: Item.Quote?
    /// Articles only: whether the reader has read it.
    public let isRead: Bool
    /// What the reader has done to the post, from the item the row is
    /// shown from; nil when no action applies. A row that keeps its own
    /// bookmark (`keepsOwnBookmark`) has only that bookmark, which Influx
    /// keeps itself.
    public let viewer: Item.Viewer?
    /// Where the links in `body` sit and go.
    public let links: [Item.Link]
    /// The author's profile picture, or an article's feed icon.
    public var authorAvatar: String? = nil
    public var feedPicture: String? = nil
    public var feedTitle: String? = nil
    /// The first booster's profile picture.
    public var boosterAvatar: String? = nil
    /// When the row's own item says it happened: when it was posted, or
    /// boosted, but never after it was fetched. The row shows this time;
    /// it differs from `sortDate` when the row arrived late and was placed
    /// below the reader's line instead (ADR 0041).
    public var postedAt: Date? = nil
    /// When the post was first boosted, for a row with boosters: the
    /// earliest dated boost in scope, never after it was fetched. Nil for a
    /// row boosted only by rich feeds' reposts, which carry no time of
    /// their own (`hasUndatedBoost`).
    public var boostedAt: Date? = nil
    /// When the row first arrived on this device: the earliest fetch of
    /// any of its copies, which may not be the copy it is shown from. A
    /// refetch keeps the first time.
    public var fetchedAt: Date? = nil
    /// When another of the reader's devices first got the row, when that
    /// was before this device did (#419): the placing time of the position
    /// the devices agreed through iCloud. Nil when this device got it
    /// first, or no device shared a position for it.
    public var arrivedElsewhereAt: Date? = nil
    /// The score shown beside the title, for a feed that sends one.
    public var badge: Item.Badge? = nil
    /// Whether the post's thread can be opened, which its service decides
    /// (`Source.Kind.hasThreads`), and on a rich feed the post itself, by
    /// naming one in any of its copies (ADR 0031). Never for an article.
    public var hasThread: Bool = true
    /// For a rich post, the stored copy whose thread opens: the row's own
    /// item when it names one, else another rich copy of the post that
    /// does. Nil for every other row, whose thread opens from `id`.
    public var threadItemID: Int64? = nil
    /// A rich feed's post (ADR 0031): its only timeline action is
    /// Influx's own bookmark.
    public var isRich: Bool = false
    /// When Influx Sync first stored the article the row is shown from,
    /// for one the server served (ADR 0045); nil for every other row.
    public var servedAt: Date? = nil
    /// Whether the copy that placed the row here is a rich feed's repost
    /// (#415): its arriving after the post is then what a repost does.
    public var placedByRepost: Bool = false
    /// Why the row is covered, if it is. A covered row holds no pictures,
    /// video or link card, so nothing can draw or open them, and shows
    /// `shownBody` in place of what it covers. `body` stays the post's own
    /// for filters.
    public var contentWarning: Item.ContentWarning? = nil
    /// Display only. The original fields still feed filters and sharing.
    public var translation: ReadingTranslation?
    public var quoteTranslation: ReadingTranslation?
}

extension TimelineRow {
    /// Whether Influx keeps the row's bookmark itself, keyed by its merge
    /// key and synced through iCloud, rather than the post's service:
    /// an article's, since an RSS feed has no service (ADR 0018), and a
    /// rich feed's post's, since the reader wants it kept here (ADR 0031).
    /// The bookmark is then the row's one action. A row joined from
    /// several copies is shown from its rich copy when it has one, so that
    /// copy's rule holds for it.
    public var keepsOwnBookmark: Bool { Item.keepsOwnBookmark(kind: kind, sourceKind: isRich ? .sammyFeed : nil) }
}

extension TimelineRow {
    /// When the row's post was written, the time a row shows first: for a
    /// boost, the boosted post's own time; where it sits for a row stored
    /// before that was kept.
    public var shownDate: Date {
        guard let postedAt else { return sortDate }
        return boostedBy.isEmpty ? postedAt : min(publishedAt, postedAt)
    }

    /// Whether the row is boosted but no boost says when: it came only
    /// from rich feeds' reposts, which the feed places at the original
    /// post's time (#415). When it arrived here is then the nearest thing
    /// to a boost time this device has, and its arriving after the post
    /// is no sign of trouble.
    public var hasUndatedBoost: Bool {
        !boostedBy.isEmpty && boostedAt == nil
    }

    /// Whether the row's received time shows in the late colour: it
    /// arrived after its own time (`receivedAt`), and not because an
    /// undated repost placed it. A post that came late itself stays late
    /// when such a repost joins it after.
    public var isLate: Bool {
        receivedAt != nil && !(hasUndatedBoost && placedByRepost)
    }
}

extension TimelineRow {
    /// When a late row first arrived on any of the reader's devices
    /// (`firstArrivedAt`), for a row that sits at least a minute after its
    /// own time (its post's, or its boost's for a
    /// boosted post): below the reader's line (ADR 0041), where another
    /// device placed it, or where an earlier copy of the post put it. Nil
    /// for a row that sits at its own time, and for one that arrived here
    /// within a minute of its own time.
    ///
    /// It is not `sortDate`. A row held below the line sits a millisecond
    /// after the row the reader had reached, so its `sortDate` is that
    /// other row's time. That is close to the fetch only when the reader
    /// was at the bottom (#282).
    ///
    /// A row Influx Sync served sits where the server first stored it,
    /// which is after its own time by up to one of the server's polls for
    /// every article. So it is late only when the server stored it more
    /// than one poll after its own time (`servedLateAfter`), and the time
    /// shown is when the server stored it, the same on every device.
    ///
    /// Any other row's time is the same on every device too, once the
    /// devices have agreed its position through iCloud: a phone that was
    /// put away while the Mac got the post shows when the Mac got it, not
    /// when the phone was next opened (#419).
    public var receivedAt: Date? {
        let own = boostedBy.isEmpty ? postedAt : (boostedAt ?? postedAt)
        if let servedAt {
            guard let own, servedAt.timeIntervalSince(own) > Self.servedLateAfter else { return nil }
            return servedAt
        }
        guard let own, let arrived = firstArrivedAt, sortDate.timeIntervalSince(own) >= 60,
              arrived.timeIntervalSince(own) >= 60 else { return nil }
        return arrived
    }

    /// When the row first arrived on any of the reader's devices that
    /// shared it: this device's first fetch, or another's when earlier.
    public var firstArrivedAt: Date? {
        guard let fetchedAt else { return arrivedElsewhereAt }
        return min(fetchedAt, arrivedElsewhereAt ?? fetchedAt)
    }
}

extension TimelineRow {
    /// How long after its own time Influx Sync can store an article that
    /// was on time: one poll of its feed, with the poll's jitter. The
    /// contract doesn't fix how often the server polls; this takes the
    /// interval a device polls a feed at (`RefreshCadence.feeds`).
    public static let servedLateAfter: TimeInterval = RefreshCadence.feeds * (1 + RefreshCadence.jitter)
}

extension TimelineRow {
    /// The most of a body a row shows, in UTF-16 code units. A row is drawn
    /// into one bitmap (ADR 0008), so its height must stay bounded: a
    /// Mastodon instance can allow posts of 100,000 characters, and so can
    /// a rich feed (ADR 0031). The item keeps the whole text; the row shows
    /// the start and an ellipsis, and the post's own page has the rest.
    public static let bodyLimit = 2_000

    /// The most lines of a body a row shows. The unit limit alone doesn't
    /// bound a row's height: a body of one-character lines has a thousand
    /// of them within it. Prose at the unit limit wraps to about fifty
    /// lines on a phone, so this allows a list or a poem twice that many
    /// before it cuts.
    public static let bodyLineLimit = 100

    /// The most of an article's title a row shows, in UTF-16 code units.
    /// A title is drawn whole, in the row's largest type, and a feed can
    /// send one of any length. Headlines run to a hundred or two; feeds
    /// that put a whole short post in the title, a few hundred.
    public static let titleLimit = 500

    /// The most of a name a row shows, in UTF-16 code units: the author's,
    /// and a subscription's. It is one line of the row. A feed that names
    /// every author of a paper can run to a few hundred.
    public static let nameLimit = 200

    /// `body` cut to `bodyLimit` at the last space or line break in its
    /// final tenth (else at the limit, never inside a character), or at
    /// the end of its line `bodyLineLimit` if that comes first, with an
    /// ellipsis, and the links that still fit whole.
    static func bounded(_ body: String, _ links: [Item.Link]) -> (String, [Item.Link]) {
        guard let kept = cut(body, units: bodyLimit, lines: bodyLineLimit) else { return (body, links) }
        let length = kept.utf16.count
        return (kept + "…", links.filter { $0.start + $0.length <= length })
    }

    /// `text` as one line of at most `limit` UTF-16 units, cut as a body
    /// is, with an ellipsis: a title or a name, where it is made and again
    /// where a row shows it, so a row stored before the limit is held to
    /// it too. Text within the limit comes back as it is.
    static func line(_ text: String, limit: Int) -> String {
        cut(text, units: limit, lines: 1).map { $0 + "…" } ?? text
    }

    /// The start of `text` that fits in `units` UTF-16 units and `lines`
    /// lines, without the space it ends in, or nil when all of it fits.
    /// The start stays put, so offsets into the text still hold.
    private static func cut(_ text: String, units limit: Int, lines: Int) -> Substring? {
        // Most text fits, and a row is made for every post shown, so the
        // bytes are counted before any character is read. A line break is
        // one or two of the first four bytes, or U+0085, U+2028 or U+2029
        // as UTF-8 writes them.
        var breaks = 0
        var before: (UInt8, UInt8) = (0, 0)
        for byte in text.utf8 {
            switch byte {
            case 0x0A...0x0D:
                breaks += 1
            case 0x85 where before.1 == 0xC2:
                breaks += 1
            case 0xA8 where before == (0xE2, 0x80):
                breaks += 1
            case 0xA9 where before == (0xE2, 0x80):
                breaks += 1
            default:
                break
            }
            before = (before.1, byte)
        }
        guard breaks >= lines || text.utf16.count > limit else { return nil }

        var end = text.startIndex
        var units = 0
        var linesEnded = 0
        // The last space in the final tenth of the limit.
        var space: String.Index?
        var cutAt: String.Index?
        while end < text.endIndex {
            let character = text[end]
            if character.isNewline {
                linesEnded += 1
                if linesEnded == lines {
                    cutAt = end
                    break
                }
            }
            // The last whole character that fits.
            let width = character.utf16.count
            if units + width > limit {
                cutAt = space ?? end
                break
            }
            if character.isWhitespace, units >= limit * 9 / 10 { space = end }
            units += width
            end = text.index(after: end)
        }
        guard let cutAt else { return nil }
        var kept = text[..<cutAt]
        while let last = kept.last, last.isWhitespace { kept = kept.dropLast() }
        return kept
    }
}

extension Item.Quote {
    /// What a row lays out of the quoted post: its body without the space
    /// around it, held to a row's own limits. The card shows six lines, and
    /// measuring text costs by its whole length, which can be 100,000
    /// characters (ADR 0031). `body` stays whole, for the quoted post's own
    /// page, for search and for filters.
    public var excerpt: String {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        return TimelineRow.bounded(text, []).0
    }
}

extension TimelineRow: FetchableRecord {
    /// Boost names are joined with the unit separator, which no display
    /// name contains.
    static let boosterSeparator = "\u{1F}"

    public init(row: Row) throws {
        id = row["id"]
        kind = row["kind"]
        mergeKey = row["mergeKey"]
        sourceID = row["sourceID"]
        sourceTitle = row["sourceTitle"]
        colorIndex = row["colorIndex"]
        authorName = Self.line(row["authorName"], limit: Self.nameLimit)
        authorHandle = row["authorHandle"]
        let fullTitle: String? = row["title"]
        title = fullTitle.map { Self.line($0, limit: Self.titleLimit) }
        let fullBody: String = row["body"]
        url = row["url"]
        publishedAt = row["publishedAt"]
        sortDate = row["sortDate"]
        postedAt = row["postedAt"]
        boostedAt = row["boostedAt"]
        fetchedAt = row["fetchedAt"]
        let agreedArrival: Date? = row["agreedArrival"]
        if let agreedArrival, let fetchedAt, agreedArrival < fetchedAt { arrivedElsewhereAt = agreedArrival }
        let boosters: String? = row["boosters"]
        boostedBy = boosters.map { $0.components(separatedBy: Self.boosterSeparator) } ?? []
        replyToHandle = row["replyToHandle"]
        // Read leniently, but never as no warning: a mark this build can't
        // read still covers the post.
        let warning: String? = row["contentWarning"]
        contentWarning = warning.map {
            (try? JSONDecoder().decode(Item.ContentWarning.self, from: Data($0.utf8)))
                ?? Item.ContentWarning(reason: "Sensitive content", coversText: true)
        }
        let isCovered = contentWarning != nil
        let card: String? = isCovered ? nil : row["linkCard"]
        linkCard = try card.map { try JSONDecoder().decode(Item.LinkCard.self, from: Data($0.utf8)) }
        let media: String? = isCovered ? nil : row["media"]
        self.media = try media.map { try JSONDecoder().decode([Item.Media].self, from: Data($0.utf8)) } ?? []
        let quoted: String? = row["quote"]
        quote = try quoted.map { try JSONDecoder().decode(Item.Quote.self, from: Data($0.utf8)) }
        isRead = row["isRead"]
        let viewer: String? = row["viewer"]
        let sourceKind = Source.Kind(rawValue: row["sourceKind"] as String)
        if Item.keepsOwnBookmark(kind: kind, sourceKind: sourceKind) {
            self.viewer = Item.Viewer(bookmarked: row["articleBookmarked"])
        } else {
            self.viewer = try viewer.map { try JSONDecoder().decode(Item.Viewer.self, from: Data($0.utf8)) }
        }
        let links: String? = row["links"]
        // Most posts have no links; skip the decoder for them.
        authorAvatar = row["authorAvatar"]
        feedPicture = row["feedPicture"]
        feedTitle = row["feedTitle"]
        boosterAvatar = row["boosterAvatar"]
        let allLinks = try links.flatMap { $0 == "[]" ? nil : try JSONDecoder().decode([Item.Link].self, from: Data($0.utf8)) } ?? []
        (body, self.links) = Self.bounded(fullBody, allLinks)
        // Read leniently: a badge this build can't read is no badge, never
        // a row that fails.
        let badge: String? = row["badge"]
        self.badge = badge.flatMap { try? JSONDecoder().decode(Item.Badge.self, from: Data($0.utf8)) }
        servedAt = row["servedAt"]
        placedByRepost = row["placedByRepost"]
        isRich = kind == .post && sourceKind == .sammyFeed
        threadItemID = isRich ? row["threadItemID"] : nil
        hasThread = kind == .post && (sourceKind?.hasThreads == true || threadItemID != nil)
    }
}

extension Item.Kind: DatabaseValueConvertible {}
