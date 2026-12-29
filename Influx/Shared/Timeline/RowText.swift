// The attributed strings a row draws. Layout measures exactly these strings
// and the row draws exactly these strings, so measured and drawn heights
// cannot disagree.
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
import InfluxKit

enum RowText {
    /// The name, followed by the handle when it shares the name's line.
    static func headerName(_ row: TimelineRow, _ type: Typography, withHandle: Bool) -> NSMutableAttributedString {
        let text = NSMutableAttributedString(string: row.feedTitle ?? row.authorName, attributes: attributes(type.meta, Broadsheet.ink, singleLine: true))
        if withHandle, !row.authorHandle.isEmpty {
            text.append(NSAttributedString(string: "  \(row.authorHandle)", attributes: attributes(type.meta, Broadsheet.ink2, singleLine: true)))
        }
        return text
    }

    /// The header shows when the row's post was written. A boosted post
    /// then shows a rocket and when it was boosted (#270): "Sun 8:46 PM
    /// 🚀 9:58 PM". A row that arrived late can sit below its own time's
    /// place (ADR 0041): it then shows an arrow and when it arrived on this
    /// device, in the late colour (#261, #282): "Sun 5:11 PM → 5:19 PM".
    /// A rich feed's repost says nothing of when it was reposted, so one
    /// that came in later shows a rocket with no time, then the arrow, in
    /// the ordinary colour (#415): "Sun 10:28 AM 🚀 → 6:50 PM". A tap on
    /// the time of a row with an arrow explains it (`RowHit.arrival`).
    /// `withLater` false leaves the boost and received times out, for a
    /// header too narrow to hold them: they then take a line of their own
    /// (`laterLine`).
    static func time(_ row: TimelineRow, _ type: Typography, withLater: Bool = true) -> NSAttributedString {
        let text = NSMutableAttributedString(string: " · \(row.shownDate.formatted(.dateTime.weekday(.abbreviated).hour().minute()))",
                                             attributes: attributes(type.meta, Broadsheet.ink2, singleLine: true))
        if withLater, let later = later(row, type, singleLine: true) {
            text.append(NSAttributedString(string: " ", attributes: attributes(type.meta, Broadsheet.ink2, singleLine: true)))
            text.append(later)
        }
        return text
    }

    /// The boost and received times on a line of their own, under the
    /// header: "🚀 9:58 PM", "→ 5:19 PM" or both. Nil for a row that has
    /// neither.
    static func laterLine(_ row: TimelineRow, _ type: Typography) -> NSAttributedString? {
        later(row, type, singleLine: false)
    }

    private static func later(_ row: TimelineRow, _ type: Typography, singleLine: Bool) -> NSAttributedString? {
        let boosted = boostDate(row), received = row.receivedAt
        guard boosted != nil || received != nil else { return nil }
        let text = NSMutableAttributedString()
        var previous = row.shownDate
        if let boosted {
            text.append(NSAttributedString(string: "🚀 \(laterText(boosted, after: previous))",
                                           attributes: attributes(type.meta, Broadsheet.ink2, singleLine: singleLine)))
            previous = boosted
        } else if row.hasUndatedBoost {
            text.append(NSAttributedString(string: "🚀", attributes: attributes(type.meta, Broadsheet.ink2, singleLine: singleLine)))
        }
        if let received {
            text.append(NSAttributedString(string: "\(text.length == 0 ? "" : " ")→ \(laterText(received, after: previous))",
                                           attributes: attributes(type.meta, row.isLate ? Broadsheet.late : Broadsheet.ink2,
                                                                  singleLine: singleLine)))
        }
        return text
    }

    /// When a boosted post was boosted, for one boosted at least a minute
    /// after it was written; nil for any other row, and for a boost with no
    /// time of its own (`TimelineRow.hasUndatedBoost`).
    static func boostDate(_ row: TimelineRow) -> Date? {
        guard !row.boostedBy.isEmpty, let boosted = row.boostedAt,
              boosted.timeIntervalSince(row.shownDate) >= 60 else { return nil }
        return boosted
    }

    /// A later time, with its day only when that differs from the time
    /// before it.
    static func laterText(_ later: Date, after earlier: Date) -> String {
        Calendar.current.isDate(later, inSameDayAs: earlier)
            ? later.formatted(.dateTime.hour().minute())
            : later.formatted(.dateTime.weekday(.abbreviated).hour().minute())
    }

    /// The handle on a line of its own, for when it doesn't fit beside the
    /// name. It may wrap, breaking after a dot or before the server's "@"
    /// rather than mid-word; nil when the row has no handle.
    static func handle(_ row: TimelineRow, _ type: Typography) -> NSAttributedString? {
        guard !row.authorHandle.isEmpty else { return nil }
        return NSAttributedString(string: breakable(row.authorHandle), attributes: attributes(type.meta, Broadsheet.ink2))
    }

    /// `handle` with zero-width spaces where a line may break: after each
    /// dot and before every "@" but the first.
    static func breakable(_ handle: String) -> String {
        var result = ""
        for (index, character) in handle.enumerated() {
            if character == "@", index > 0 { result.append("\u{200B}") }
            result.append(character)
            if character == "." { result.append("\u{200B}") }
        }
        return result
    }

    /// "Boosted by …" or "Replying to …", or nil when the row has neither.
    /// The boost's time is in the header (`time`).
    static func context(_ row: TimelineRow, _ type: Typography) -> NSAttributedString? {
        guard let line = contextLine(row) else { return nil }
        return NSAttributedString(string: line, attributes: attributes(type.meta, Broadsheet.ink2))
    }

    static func contextLine(_ row: TimelineRow) -> String? {
        if row.boostedBy.isEmpty {
            return row.replyToHandle.map { "Replying to \($0)" }
        }
        return switch row.boostedBy.count {
        case 1:
            "Boosted by \(row.boostedBy[0])"
        case 2:
            "Boosted by \(row.boostedBy[0]) and \(row.boostedBy[1])"
        default:
            "Boosted by \(row.boostedBy[0]) and \(row.boostedBy.count - 1) others"
        }
    }

    /// What VoiceOver reads for a row, since its text is only in a bitmap.
    static func accessibilityLabel(_ row: TimelineRow) -> String {
        var parts = [row.feedTitle ?? row.authorName]
        if let context = contextLine(row) { parts.append(context) }
        if let badge = row.badge { parts.append(badge.spoken) }
        if let title = row.shownTitle { parts.append(title) }
        parts.append(row.shownBody)
        if let label = row.translation?.label { parts.append(label) }
        if let card = row.linkCard { parts.append("Link: \(card.title), \(card.site)") }
        if let quote = row.shownQuote, quote.isUnavailable {
            parts.append(quoteUnavailableLabel(quote))
        } else if let quote = row.shownQuote {
            let body = quote.excerpt
            parts.append(body.isEmpty ? "Quoting \(quote.authorName)" : "Quoting \(quote.authorName): \(body)")
            if let label = row.quoteTranslation?.label { parts.append(label) }
            if let image = quote.image { parts.append(mediaLabel(image)) }
        }
        parts += row.media.map(mediaLabel)
        let posted = row.shownDate
        var times = [posted.formatted(date: .abbreviated, time: .shortened)]
        var previous = posted
        if let boosted = boostDate(row) {
            times.append("boosted \(laterText(boosted, after: previous))")
            previous = boosted
        }
        if let received = row.receivedAt {
            times.append("\(row.hasUndatedBoost ? "boosted, " : "")received \(laterText(received, after: previous))\(row.isLate ? ", late" : "")")
        }
        parts.append(times.count == 1 ? times[0] : "Posted " + times.joined(separator: ", "))
        if let viewer = row.viewer {
            let state = [viewer.liked ? "Liked" : nil, viewer.boosted ? "Boosted" : nil, viewer.bookmarked ? "Bookmarked" : nil].compactMap { $0 }
            if !state.isEmpty { parts.append(state.joined(separator: ", ")) }
        }
        return parts.joined(separator: ". ")
    }

    static func spokenLabel(_ row: TimelineRow) -> NSAttributedString {
        let words = NSMutableAttributedString(string: accessibilityLabel(row))
        #if os(iOS)
        let attribute = NSAttributedString.Key.accessibilitySpeechLanguage
        #else
        let attribute = NSAttributedString.Key.accessibilityLanguage
        #endif
        var start = 0
        func tag(_ text: String?, _ value: ReadingTranslation?) {
            guard let value, let text, !text.isEmpty else { return }
            let range = (words.string as NSString).range(of: text, options: .literal,
                                                        range: NSRange(location: start, length: words.length - start))
            if range.location != NSNotFound {
                words.addAttribute(attribute, value: value.language, range: range)
                start = NSMaxRange(range)
            }
        }
        tag(row.shownTitle, row.translation)
        tag(row.shownBody, row.translation)
        tag(row.shownQuote?.excerpt, row.quoteTranslation)
        return words
    }

    /// "Image: <alt text>", or just the kind when there is none.
    static func mediaLabel(_ item: Item.Media) -> String {
        let kind = switch item.kind {
        case .image: "Image"
        case .gif: "GIF"
        case .video: "Video"
        }
        return item.altText.map { "\(kind): \($0)" } ?? kind
    }

    /// "Play video: <alt text>", for a button that plays `item`; nil when
    /// a tap doesn't play it.
    static func playLabel(_ item: Item.Media) -> String? {
        guard VideoPlayback.canPlay(item) else { return nil }
        let action = item.kind == .gif ? "Play GIF" : "Play video"
        return item.altText.map { "\(action): \($0)" } ?? action
    }

    /// The badge's text, set on its tone's colour (`RowRenderer`).
    static func badge(_ row: TimelineRow, _ type: Typography) -> NSAttributedString? {
        guard let badge = row.badge else { return nil }
        let font = PlatformFont.systemFont(ofSize: type.meta.pointSize, weight: .semibold)
        return NSAttributedString(string: badge.text, attributes: attributes(font, Broadsheet.paper, singleLine: true))
    }

    static func translation(_ text: String, _ type: Typography) -> NSAttributedString {
        let result = NSMutableAttributedString(string: text, attributes: attributes(type.meta, Broadsheet.ink2))
        result.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue,
                            range: NSRange(location: 0, length: result.length))
        return result
    }

    static func title(_ row: TimelineRow, _ type: Typography) -> NSAttributedString? {
        row.shownTitle.map { NSAttributedString(string: $0, attributes: attributes(type.title, Broadsheet.ink)) }
    }

    /// The body, with its links underlined. Underlines don't change the
    /// text's height, so a row measures the same with or without links.
    /// An article's body is its excerpt, set a little smaller than a post.
    static func body(_ row: TimelineRow, _ type: Typography) -> NSAttributedString {
        let font = row.kind == .article ? type.excerpt : type.body
        let string = NSMutableAttributedString(string: row.shownBody, attributes: attributes(font, Broadsheet.ink, lineSpacing: (font.pointSize * 0.2).rounded()))
        for link in row.shownLinks {
            guard let range = range(of: link, in: string) else { continue }
            string.addAttributes([
                .underlineStyle: NSUnderlineStyle.single.rawValue,
                .underlineColor: Broadsheet.ink2,
            ], range: range)
        }
        return string
    }

    /// `link`'s run of `string`, if it fits inside it.
    static func range(of link: Item.Link, in string: NSAttributedString) -> NSRange? {
        guard link.start >= 0, link.length > 0, link.start + link.length <= string.length else { return nil }
        return NSRange(location: link.start, length: link.length)
    }

    /// The link under `point` in a body laid out at `width`, with `point`
    /// measured from the body's top left. Laid out again here, at tap time,
    /// with the same string and width as the row was measured with.
    static func link(at point: CGPoint, in row: TimelineRow, width: CGFloat, _ type: Typography) -> URL? {
        guard !row.shownLinks.isEmpty else { return nil }
        let string = body(row, type)
        let storage = NSTextStorage(attributedString: string)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        // A finger is wider than a glyph: try a little either side too.
        for dx in [0, -8, 8] as [CGFloat] {
            let probe = CGPoint(x: point.x + dx, y: point.y)
            let glyph = layout.glyphIndex(for: probe, in: container)
            let bounds = layout.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
            guard bounds.insetBy(dx: -8, dy: -4).contains(probe) else { continue }
            let index = layout.characterIndexForGlyph(at: glyph)
            for link in row.shownLinks {
                if let range = range(of: link, in: string), NSLocationInRange(index, range) {
                    return URL(string: link.url)
                }
            }
        }
        return nil
    }

    /// Where the author's profile lives on the web: `@user@host` is a
    /// Mastodon account, `@handle` a Bluesky one when the post is on
    /// bsky.app. Nil for anything else, such as an article's site.
    static func profileURL(_ row: TimelineRow) -> URL? {
        guard row.kind == .post, row.authorHandle.hasPrefix("@") else { return nil }
        let parts = row.authorHandle.dropFirst().split(separator: "@")
        if parts.count == 2 {
            return URL(string: "https://\(parts[1])/@\(parts[0])")
        }
        if parts.count == 1, row.url?.hasPrefix("https://bsky.app/") == true {
            return URL(string: "https://bsky.app/profile/\(parts[0])")
        }
        return nil
    }

    /// The symbol an action's icon shows, and whether it is switched on.
    static func symbol(_ action: RowAction, _ viewer: Item.Viewer) -> (name: String, on: Bool) {
        switch action {
        case .thread: ("bubble.left", false)
        case .boost: ("arrow.2.squarepath", viewer.boosted)
        case .like: (viewer.liked ? "heart.fill" : "heart", viewer.liked)
        case .bookmark: (viewer.bookmarked ? "bookmark.fill" : "bookmark", viewer.bookmarked)
        }
    }

    /// What VoiceOver calls an action: what it does now.
    static func actionName(_ action: RowAction, _ viewer: Item.Viewer) -> String {
        switch action {
        case .thread: "Open thread"
        case .boost: viewer.boosted ? "Undo boost" : "Boost"
        case .like: viewer.liked ? "Unlike" : "Like"
        case .bookmark: viewer.bookmarked ? "Remove bookmark" : "Bookmark"
        }
    }

    static func linkSite(_ card: Item.LinkCard, _ type: Typography) -> NSAttributedString {
        NSAttributedString(string: card.site.uppercased(), attributes: attributes(type.meta, Broadsheet.ink2, singleLine: true))
    }

    static func linkTitle(_ card: Item.LinkCard, _ type: Typography) -> NSAttributedString {
        NSAttributedString(string: card.title, attributes: attributes(type.linkTitle, Broadsheet.ink))
    }

    /// The card's description, or nil when it has none or only repeats
    /// the title.
    static func linkSummary(_ card: Item.LinkCard, _ type: Typography) -> NSAttributedString? {
        guard let summary = card.summary, summary != card.title else { return nil }
        return NSAttributedString(string: summary, attributes: attributes(type.linkSummary, Broadsheet.ink2))
    }

    /// "Name  @handle" on a quoted post's card.
    static func quoteHeader(_ quote: Item.Quote, _ type: Typography) -> NSAttributedString {
        let text = NSMutableAttributedString(string: quote.authorName, attributes: attributes(type.meta, Broadsheet.ink, singleLine: true))
        text.append(NSAttributedString(string: "  \(quote.authorHandle)", attributes: attributes(type.meta, Broadsheet.ink2, singleLine: true)))
        return text
    }

    static func quoteBody(_ quote: Item.Quote, _ type: Typography) -> NSAttributedString? {
        let body = quote.excerpt
        guard !body.isEmpty else { return nil }
        return NSAttributedString(string: body, attributes: attributes(type.linkSummary, Broadsheet.ink))
    }

    /// What an unavailable quote's card says, on one line cut short.
    static let quoteUnavailableText = "Quoted post unavailable"

    static func quoteUnavailable(_ type: Typography) -> NSAttributedString {
        NSAttributedString(string: quoteUnavailableText, attributes: attributes(type.quoteUnavailable, Broadsheet.ink2, singleLine: true))
    }

    /// What VoiceOver reads for an unavailable quote: what it says, and
    /// where the post was when that is known.
    static func quoteUnavailableLabel(_ quote: Item.Quote) -> String {
        guard let site = site(of: quote) else { return quoteUnavailableText }
        return "\(quoteUnavailableText), \(site)"
    }

    /// The host a quote's address names, without its `www.`.
    static func site(of quote: Item.Quote) -> String? {
        guard var host = quote.url.flatMap({ URL(string: $0)?.host() }), !host.isEmpty else { return nil }
        if host.hasPrefix("www.") { host.removeFirst(4) }
        return host
    }

    /// Where the quoted post lives, as its host (the other network's host
    /// for a bridged post), or nil without a web address.
    static func quoteSite(_ quote: Item.Quote, _ type: Typography) -> NSAttributedString? {
        guard let host = site(of: quote) else { return nil }
        return NSAttributedString(string: host, attributes: attributes(type.meta, Broadsheet.ink2, singleLine: true))
    }

    /// The letter a missing avatar shows: the name's first letter or digit.
    static func monogram(_ row: TimelineRow) -> String {
        let name = row.kind == .article ? row.sourceTitle : row.authorName
        return name.first { $0.isLetter || $0.isNumber }.map { String($0).uppercased() } ?? "•"
    }

    private static func attributes(_ font: PlatformFont, _ color: PlatformColor, singleLine: Bool = false, lineSpacing: CGFloat = 0) -> [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = singleLine ? .byTruncatingTail : .byWordWrapping
        paragraph.lineSpacing = lineSpacing
        return [.font: font, .foregroundColor: color, .paragraphStyle: paragraph]
    }
}
