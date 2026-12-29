// What a tap on a timeline row reaches. A row is one bitmap, so
// its parts are found from its geometry: the same frames it was drawn in.
import CoreGraphics
import Foundation
import InfluxKit

enum RowHit {
    /// One of the icons along the bottom of a post.
    case action(RowAction, TimelineRow)
    /// The "Replying to" chip, or the rest of a post: its thread, where
    /// its service has threads.
    case thread(TimelineRow)
    /// The rest of a post with no thread to open: the post on its own in
    /// the Reader, with its media, bookmark and a way to its original.
    case post(TimelineRow)
    /// A video or gif tile the system player can play.
    case video(Item.Media)
    /// A picture, with the post's others to move on to.
    case image(PostPictures)
    /// A link in the text, the link card, or the author.
    case link(URL)
    /// Anywhere on an article: its page, which also marks it read.
    case article(TimelineRow, URL?)
    case reader(ReaderDestination)
    /// A row's time when it shows when the row arrived: what this device
    /// knows about why (#415).
    case arrival(TimelineRow)
    case translation(TimelineRow, quote: Bool)

    /// `point` is measured from the row's top left. The icons come first,
    /// since their tap targets reach a little past the icons themselves.
    static func at(_ point: CGPoint, in row: TimelineRow, geometry: RowGeometry, typography: Typography) -> RowHit? {
        if geometry.translation?.contains(point) == true { return .translation(row, quote: false) }
        if geometry.quoteTranslation?.contains(point) == true { return .translation(row, quote: true) }
        for (action, frame) in zip(RowAction.available(for: row), geometry.actions) where RowLayout.target(around: frame).contains(point) {
            return .action(action, row)
        }
        for (index, frame) in geometry.media.enumerated() where frame.contains(point) && row.media.indices.contains(index) {
            if VideoPlayback.canPlay(row.media[index]) { return .video(row.media[index]) }
            if let pictures = PostPictures(in: row.media, openedAt: index) { return .image(pictures) }
        }
        if let frame = geometry.link, frame.contains(point), let card = row.linkCard, let hit = cardHit(card, row: row) {
            return hit
        }
        if let frame = geometry.quote, frame.contains(point), let quote = row.quote, let hit = quoteHit(quote) {
            return hit
        }
        if geometry.body.contains(point),
           let url = RowText.link(at: CGPoint(x: point.x - geometry.body.minX, y: point.y - geometry.body.minY),
                                  in: row, width: geometry.body.width, typography) {
            return .link(url)
        }
        // The context line is a "Replying to" chip only when it says so.
        // Without a thread, the chip has nothing to open.
        if let frame = geometry.context, row.boostedBy.isEmpty, row.replyToHandle != nil, frame.insetBy(dx: 0, dy: -6).contains(point) {
            return row.hasThread ? .thread(row) : nil
        }
        // Every received time explains itself, the late colour above all
        // (#415): the whole time, or its own line when it has one.
        if let frame = arrivalFrame(row, geometry: geometry), frame.insetBy(dx: -4, dy: -8).contains(point) {
            return .arrival(row)
        }
        if geometry.header.insetBy(dx: 0, dy: -6).contains(point) || geometry.avatar.contains(point)
            || geometry.handle?.insetBy(dx: 0, dy: -6).contains(point) == true,
           let profile = RowText.profileURL(row) {
            return .link(profile)
        }
        return opening(row)
    }

    /// Where a tap opens the explanation of `row`'s received time: the
    /// received time's own line when it has one, else the header's time.
    /// Nil for a row that shows no received time.
    static func arrivalFrame(_ row: TimelineRow, geometry: RowGeometry) -> CGRect? {
        guard row.receivedAt != nil else { return nil }
        return geometry.later ?? geometry.time
    }

    /// What a tap on the rest of `row`, away from its links and icons,
    /// opens; also what a link back to the item opens (`ItemLink`).
    static func opening(_ row: TimelineRow) -> RowHit? {
        switch row.kind {
        case .post:
            return row.hasThread ? .thread(row) : .post(row)
        case .article:
            return .article(row, ItemMenu.originalURL(row))
        }
    }

    private static func cardHit(_ card: Item.LinkCard, row: TimelineRow) -> RowHit? {
        guard let url = URL(string: card.url), ["https", "http"].contains(url.scheme?.lowercased()) else { return nil }
        if row.kind == .article, row.url == card.url { return .article(row, url) }
        // A rich post's card may open its long-form article, read from the
        // post's thread when the page opens (ADR 0031).
        let longform = row.isRich ? row.threadItemID.map { ArticleDestination.Longform.post(itemID: $0) } : nil
        return .reader(.article(ArticleDestination(card: card, url: url, longform: longform)))
    }

    private static func quoteHit(_ quote: Item.Quote) -> RowHit? {
        if !quote.isUnavailable { return .reader(.quote(quote)) }
        return quote.url.flatMap(URL.init(string:)).map { .link($0) }
    }

    /// The row's actions as VoiceOver lists them.
    static func accessibilityActions(for row: TimelineRow) -> [(name: String, hit: RowHit)] {
        var actions: [(name: String, hit: RowHit)] = []
        if let action = row.translation?.action { actions.append((action, .translation(row, quote: false))) }
        if let action = row.quoteTranslation?.action { actions.append((action + " for quote", .translation(row, quote: true))) }
        let icons = RowAction.available(for: row)
        if let viewer = row.viewer {
            actions += icons.map { (RowText.actionName($0, viewer), .action($0, row)) }
        }
        if row.hasThread, !icons.contains(.thread) {
            // A rich post's icons are only its bookmark, but it may have a
            // thread.
            actions.append(("Open thread", .thread(row)))
        } else if row.kind == .post, !row.hasThread {
            actions.append(("Open post", .post(row)))
        }
        if let card = row.linkCard, let hit = cardHit(card, row: row) {
            actions.append(("Open link: \(card.title)", hit))
        }
        if let quote = row.shownQuote, let hit = quoteHit(quote) {
            actions.append((quote.isUnavailable ? "Open quoted post's address" : "Open quoted post by \(quote.authorName)", hit))
        }
        for link in row.shownLinks {
            guard let url = URL(string: link.url), let range = Range(NSRange(location: link.start, length: link.length), in: row.shownBody) else { continue }
            actions.append(("Open \(row.shownBody[range])", .link(url)))
        }
        if let video = row.media.first(where: VideoPlayback.canPlay) {
            actions.append((video.kind == .gif ? "Play GIF" : "Play video", .video(video)))
        }
        for index in row.media.indices {
            guard let pictures = PostPictures(in: row.media, openedAt: index) else { continue }
            actions.append((pictures.all.count == 1 ? "Open image" : "Open image \(pictures.opened + 1)", .image(pictures)))
        }
        if row.receivedAt != nil {
            actions.append((row.isLate ? "Why is this time late?" : "Why this time?", .arrival(row)))
        }
        if let profile = RowText.profileURL(row) {
            actions.append(("Open \(row.authorName)'s profile", .link(profile)))
        }
        if row.kind == .article {
            actions.append(("Open article", .article(row, ItemMenu.originalURL(row))))
        } else if let original = ItemMenu.original(of: row) {
            actions.append(("Open original", original))
        }
        return actions
    }
}
