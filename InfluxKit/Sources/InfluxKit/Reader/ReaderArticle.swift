import Foundation

/// The native Reader stores words, web links and the addresses of the
/// article's own pictures. It never executes page markup.
public struct ReaderArticle: Codable, Sendable, Hashable {
    /// Raised whenever extraction gets better. A page kept under an older
    /// format is fetched again when it is opened, and kept if that fails.
    public static let currentFormat = 3

    public struct Image: Codable, Sendable, Hashable {
        public var url: String
        public var width: Int?
        public var height: Int?
        public var alt: String?
    }

    /// One block of the article. Before format 2 every block was body text.
    public struct Paragraph: Codable, Sendable, Hashable {
        public enum Kind: String, Codable, Sendable {
            case heading, subheading, standfirst, quote, item, caption, image
        }

        public var text: String
        public var links: [Item.Link]
        /// Nil is body text.
        public var kind: Kind?
        /// An ordered list item's number.
        public var number: Int?
        /// For an image block; its text is the caption or credit.
        public var image: Image?

        init(text: String, links: [Item.Link], kind: Kind? = nil, number: Int? = nil, image: Image? = nil) {
            self.text = text
            self.links = links
            self.kind = kind
            self.number = number
            self.image = image
        }
    }

    public var paragraphs: [Paragraph]
    /// Who wrote it, from the page's byline.
    public var byline: String?
    /// When it was published, from the page.
    public var published: Date?
    /// Nil for pages kept before format 2.
    public var format: Int?

    init(paragraphs: [Paragraph], byline: String? = nil, published: Date? = nil, format: Int? = ReaderArticle.currentFormat) {
        self.paragraphs = paragraphs
        self.byline = byline
        self.published = published
        self.format = format
    }

    public var minutes: Int {
        let words = paragraphs.reduce(0) { total, block in
            block.kind == .image || block.kind == .caption ? total : total + block.text.split(whereSeparator: \.isWhitespace).count
        }
        return max(1, (words + 219) / 220)
    }

    /// The blocks to show under a page that already shows `title` as its
    /// headline: a first heading that repeats it is left out.
    public func blocks(under title: String) -> [Paragraph] {
        guard let index = paragraphs.prefix(4).firstIndex(where: { $0.kind != .image }),
              [.heading, .subheading].contains(paragraphs[index].kind),
              Self.sameTitle(paragraphs[index].text, title) else { return paragraphs }
        var blocks = paragraphs
        blocks.remove(at: index)
        return blocks
    }

    /// Prefer the article element, then main, then paragraphs in the body.
    /// Ignore site furniture even when it is nested inside the article.
    static func extract(_ html: String, base: URL?) -> Self? {
        var extractor = ReaderExtractor(html: html, base: base)
        return extractor.run()
    }

    static func normalized(_ text: String) -> String {
        text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.map(String.init).joined()
    }

    /// A page's title is often its headline with the site's name after it.
    static func sameTitle(_ heading: String, _ title: String) -> Bool {
        let heading = normalized(heading), title = normalized(title)
        guard !heading.isEmpty, !title.isEmpty else { return false }
        return heading == title || (heading.count >= 12 && title.hasPrefix(heading)) || (title.count >= 12 && heading.hasPrefix(title))
    }

    /// A quoted attribute may contain a literal closing angle bracket.
    static func endOfTag(in rest: Substring) -> String.Index? {
        var quote: Character?
        for index in rest.indices {
            let character = rest[index]
            if let open = quote {
                if character == open { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == ">" {
                return index
            }
        }
        return nil
    }
}

/// One pass over a page's markup, then a tidy of what it found.
private struct ReaderExtractor {
    typealias Paragraph = ReaderArticle.Paragraph

    let html: String
    let base: URL?

    // Candidates: body, main, article.
    var candidates = [[Paragraph]](repeating: [], count: 3)
    var bestArticle = [Paragraph]()
    var bestLength = 0
    /// The writer and date found inside the chosen article, and those found
    /// outside any article while one is open, so a story preview's byline
    /// doesn't stand for the article that wins.
    var bestByline = "", bestPublished: Date?
    var outside: (byline: String, published: Date?)?
    var articleLength = 0
    var sections: [String] = []
    /// Whether the page has a main column the reader went into.
    var sawMain = false

    /// An element whose contents are skipped, and how deep it is nested in itself.
    var ignored: (name: String, depth: Int)?
    /// An element whose text is the byline, kept apart from the body.
    var bylineElement: (name: String, depth: Int)?
    var bylineText = ""
    /// A date inside the byline wrapper (a <time>, or a date-class element): its
    /// words are the publication date, not the writer's name.
    var bylineDate: (name: String, depth: Int)?
    var captionElement: (name: String, depth: Int)?
    var standfirstElement: (name: String, depth: Int)?
    var headingLevel: Int?
    var quoteDepth = 0
    var itemDepth = 0
    /// Open lists, innermost last. `next` is the number the next item takes (nil for bullets, or a
    /// reversed list with no start, whose count a single pass can't know), `step` is -1 for a
    /// reversed list, `depth` is `itemDepth` when the list opened, and `open` says whether one of
    /// its items is still open, since HTML lets `</li>` be left out.
    var lists: [(next: Int?, step: Int, depth: Int, open: Bool)] = []
    var itemNumber: Int?
    var figureDepth = 0
    /// Inside an article's own header, plain lines are its kicker, byline
    /// and share line; only its headings, pictures and summary are kept.
    var headerDepth = 0
    var pictureSource: String?
    /// Pictures already kept, per candidate, so markup around the article can't hide its own.
    var seenImages = [Set<String>](repeating: [], count: 3)

    var paragraph = Paragraph(text: "", links: [])
    var length = 0
    var anchor: (start: Int, url: String)?
    var pendingSpace = false

    // From the head.
    var inTitle = false
    var pageTitle = ""
    var metaTitle: String?
    var metaDescription: String?
    var metaAuthor: String?
    var metaPublished: Date?
    var published: Date?

    init(html: String, base: URL?) {
        self.html = html
        self.base = base
    }

    var level: Int { sections.contains("article") ? 2 : sections.isEmpty ? 0 : 1 }

    static let skippedElements: Set<String> = [
        "head", "script", "style", "nav", "footer", "aside", "form", "noscript", "svg", "template",
        "button", "select", "textarea", "iframe", "object", "video", "audio", "canvas", "dialog", "math",
    ]
    static let rawText: Set<String> = ["script", "style", "noscript", "template", "textarea", "title", "svg", "math"]
    static let voidElements: Set<String> = [
        "area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "source", "track", "wbr", "param",
    ]
    static let blockElements: Set<String> = [
        "p", "div", "li", "ul", "ol", "section", "blockquote", "br", "hr", "h1", "h2", "h3", "h4", "h5", "h6",
        "figure", "figcaption", "pre", "tr", "dd", "dt", "dl", "table", "picture", "address", "details", "summary",
    ]
    /// Class and id words of page furniture: ads, sharing, comments,
    /// newsletter boxes, related stories and author bios.
    static let furniture = [
        "ad", "ads", "adv", "advert", "adverts", "advertisement", "advertising", "dfp", "gpt", "sponsor", "sponsored",
        "promo", "promoted", "newsletter", "subscribe", "subscription", "social", "share", "sharing",
        "comment", "comments", "related", "recirc", "recirculation", "storystream", "story-stream", "more-from",
        "read-more", "breadcrumb", "breadcrumbs", "popup", "modal", "sidebar", "toolbar", "outbrain", "taboola",
        "bio", "author-bio", "sr-only", "screen-reader", "visually-hidden", "skip-link", "nav", "menu", "tag-list",
    ]
    /// A byline is named by what it is: one of these ends one of its class names or its id, as in
    /// "byline", "author__byline" or "post-author", but not "article-author-ruler", which is a whole
    /// story laid out with an author line.
    static let bylineWords = ["byline", "author", "authors", "author-name", "contributor", "contributors"]
    static let dateWords = ["date", "dateline", "timestamp", "pubdate", "published", "publish-date", "time-ago"]
    static let captionWords = ["caption", "credit", "photo-credit", "image-credit", "credits"]
    static let standfirstWords = ["dek", "standfirst", "subtitle", "sub-title", "subhead", "subheadline", "article-dek"]
    static let decorativeImageWords = ["avatar", "icon", "logo", "emoji", "sprite", "spinner", "headshot", "author"]
    static let trackerHosts = [
        "doubleclick", "googlesyndication", "googleadservices", "adservice", "adsystem", "adnxs", "scorecardresearch",
        "quantserve", "facebook.com", "pixel", "analytics", "taboola", "outbrain", "chartbeat", "criteo", "moatads",
        "pubmatic", "rubiconproject", "bat.bing", "t.co", "ads",
    ]
    static let trackerPaths = ["/ads/", "/ad/", "pixel", "beacon", "spacer", "blank.gif", "1x1", "tracking", "/track"]

    /// Class names that say how a page is set up ("has-sidebar") or what it
    /// is filed under ("tag-social") rather than what an element is.
    static let modifierPrefixes = ["has-", "with-", "tag-", "category-", "cat-", "topic-", "is-", "no-", "hide-", "show-",
                                   "format-", "status-", "type-", "template-", "theme-"]

    /// The class names and id as dashed words, with a dash at each end, so
    /// a word or phrase matches only whole.
    static func words(_ attributes: [String: String]) -> String {
        let tokens = ((attributes["class"] ?? "") + " " + (attributes["id"] ?? "")).lowercased()
            .split(whereSeparator: \.isWhitespace)
            .filter { token in !modifierPrefixes.contains { token.hasPrefix($0) } }
        var dashed = "-"
        for scalar in tokens.joined(separator: " ").unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) { dashed.unicodeScalars.append(scalar) }
            else if dashed.last != "-" { dashed.append("-") }
        }
        if dashed.last != "-" { dashed.append("-") }
        return dashed
    }

    /// Whether one of the class names or the id ends with one of `list`'s words, as whole words.
    static func endsWith(_ attributes: [String: String], _ list: [String]) -> Bool {
        let tokens = ((attributes["class"] ?? "") + " " + (attributes["id"] ?? "")).lowercased()
            .split(whereSeparator: \.isWhitespace)
            .filter { token in !modifierPrefixes.contains { token.hasPrefix($0) } }
        return tokens.contains { token in
            let parts = token.split { !($0.isLetter || $0.isNumber) }
            return list.contains { word in
                let wanted = word.split(separator: "-")
                return parts.count >= wanted.count && Array(parts.suffix(wanted.count)) == wanted
            }
        }
    }

    static func matches(_ words: String, _ list: [String]) -> Bool {
        words.count > 2 && list.contains { words.contains("-\($0)-") }
    }

    /// Where in the page the tag being handled ends.
    var position: String.Index?

    /// Whether a `<time>` opened just now has words after it in the same block,
    /// as in "<time>Dec 8</time> was the day…", rather than standing alone.
    func timeRunsOn() -> Bool {
        guard let position, let close = html[position...].range(of: "</time", options: .caseInsensitive),
              let end = html[close.upperBound...].firstIndex(of: ">") else { return false }
        let after = html[html.index(after: end)...]
        let words = after.prefix { $0 != "<" }
        return words.contains { $0.isLetter || $0.isNumber }
    }

    mutating func run() -> ReaderArticle? {
        var index = html.startIndex
        while index < html.endIndex {
            let rest = html[index...]
            if rest.hasPrefix("<!--") {
                index = rest.range(of: "-->")?.upperBound ?? html.endIndex
                continue
            }
            if rest.first == "<", let next = rest.dropFirst().first, next.isLetter || "/!?".contains(next) {
                guard let end = ReaderArticle.endOfTag(in: rest) else { break }
                let tag = rest[rest.index(after: index)..<end]
                index = html.index(after: end)
                position = index
                tagFound(tag)
                // A script's or style's contents are text, not markup: a "<div" or a "<" comparison
                // in them must not open, close or hide anything, so jump to the element's end tag.
                if let raw = Self.rawContent(tag) {
                    let close = Self.endTag(raw, in: html[index...])
                    if raw == "title" { text(html[index..<(close ?? html.endIndex)]) }
                    index = close ?? html.endIndex
                }
            } else {
                let end = html[html.index(after: index)...].firstIndex(of: "<") ?? html.endIndex
                text(html[index..<end])
                index = end
            }
        }
        finish()
        finishArticle()
        let blocks: [Paragraph]
        if !bestArticle.isEmpty {
            blocks = bestArticle
            if !bestByline.isEmpty { bylineText = bestByline }
            if let bestPublished { published = bestPublished }
        } else if let found = candidates.indices.reversed().first(where: { candidates[$0].contains { $0.kind != .image } }),
                  found > 0 || !sawMain {
            // A page with a main column that came out empty has lost its story somewhere; the rest of
            // the page is its banners and footer, so there's no reader view rather than that.
            blocks = candidates[found]
        } else {
            return nil
        }
        return tidy(blocks)
    }

    /// Elements whose contents are raw text in HTML, never markup.
    static let rawContentElements: Set<String> = ["script", "style", "textarea", "title", "noscript", "xmp", "iframe", "noembed", "noframes"]

    /// The name of a raw-text element this opening tag starts, if it starts one.
    static func rawContent(_ tag: Substring) -> String? {
        guard tag.first != "/", tag.last != "/" else { return nil }
        let name = tag.prefix { $0.isLetter || $0.isNumber }.lowercased()
        return rawContentElements.contains(name) ? name : nil
    }

    /// Where `</name` starts in the text, as a whole tag name.
    static func endTag(_ name: String, in text: Substring) -> String.Index? {
        var from = text.startIndex
        while let found = text[from...].range(of: "</" + name, options: .caseInsensitive) {
            let after = text[found.upperBound...].first
            if after == nil || after == ">" || after == "/" || after!.isWhitespace { return found.lowerBound }
            from = found.upperBound
        }
        return nil
    }

    mutating func tagFound(_ tag: Substring) {
        let closing = tag.first == "/"
        let name = tag.dropFirst(closing ? 1 : 0).prefix { $0.isLetter || $0.isNumber }.lowercased()
        guard !name.isEmpty else { return }
        let selfClosing = tag.last == "/" || Self.voidElements.contains(name)

        if let skip = ignored {
            if skip.name == "head" && !closing {
                if name == "meta" { readMeta(tag.dropFirst(name.count)) }
                if name == "title" { inTitle = true }
            }
            if name == "title" && closing { inTitle = false }
            guard name == skip.name, !selfClosing else { return }
            if closing {
                ignored = skip.depth <= 1 ? nil : (skip.name, skip.depth - 1)
            } else if !Self.rawText.contains(name) {
                ignored = (skip.name, skip.depth + 1)
            }
            return
        }

        if closing {
            closeTag(name)
            return
        }

        let attributes = FeedDiscovery.attributes(of: tag.dropFirst(name.count))
        if name == "meta" { readMeta(tag.dropFirst(name.count)); return }
        if name == "title" { inTitle = true; ignored = ("title", 1); return }
        if name == "img" || name == "source" { imageFound(name, attributes); return }

        // Page furniture and anything hidden is skipped whole.
        let hidden = attributes["aria-hidden"] == "true" || attributes["hidden"] != nil
            || ["navigation", "complementary", "banner", "contentinfo", "dialog", "alert"].contains(attributes["role"] ?? "")
            // An element an ad server fills or tracks, such as a sponsored video player.
            || attributes.keys.contains { $0.hasPrefix("data-ad-") || $0.hasSuffix("-ad-id") || $0.hasSuffix("-ad-slot") }
        let words = Self.words(attributes)
        let container = ["html", "body", "main", "article"].contains(name)
        let startsSkip = Self.skippedElements.contains(name)
            || (name == "header" && level == 0)
            || (!container && !selfClosing && (hidden || Self.matches(words, Self.furniture)))
        if startsSkip && !selfClosing {
            if Self.blockElements.contains(name) || name == "header" { finish() }
            ignored = (name, 1)
            return
        }
        if bylineElement == nil, !selfClosing, !container, name != "section",
           Self.endsWith(attributes, Self.bylineWords) || attributes["rel"] == "author",
           paragraph.text.split(whereSeparator: \.isWhitespace).count <= 2 {
            // "by" before the author's name belongs to the byline, not the body.
            if ["by", "written by"].contains(paragraph.text.lowercased()) {
                paragraph = Paragraph(text: "", links: [])
                length = 0
                anchor = nil
                pendingSpace = false
            }
            finish()
            bylineElement = (name, 1)
            if !bylineText.isEmpty { bylineText.append("\n") }
            return
        }
        if let byline = bylineElement {
            if name == byline.name && !selfClosing { bylineElement = (byline.name, byline.depth + 1) }
            if Self.blockElements.contains(name), !bylineText.isEmpty, bylineText.last != "\n" { bylineText.append("\n") }
            if let date = bylineDate {
                if name == date.name && !selfClosing { bylineDate = (date.name, date.depth + 1) }
            } else if !selfClosing, name == "time" || Self.matches(words, Self.dateWords) {
                bylineDate = (name, 1)
                if !bylineText.isEmpty, bylineText.last != "\n" { bylineText.append("\n") }
            }
            if name == "time", published == nil, let date = Self.date(attributes["datetime"]) { published = date }
            return
        }
        if name == "time" && paragraph.text.isEmpty && !selfClosing && !timeRunsOn() {
            // A date on its own line is page furniture; one inside a sentence is words.
            if published == nil, let date = Self.date(attributes["datetime"]) { published = date }
            finish()
            ignored = ("time", 1)
            return
        }
        if !selfClosing, !container, !["section", "header"].contains(name), Self.matches(words, Self.dateWords), paragraph.text.isEmpty {
            finish()
            ignored = (name, 1)
            return
        }

        switch name {
        case "article", "main":
            finish()
            if name == "main" { sawMain = true }
            let wasArticle = level == 2
            if sections.count < 32 { sections.append(name) }
            if !wasArticle, level == 2 {
                outside = (bylineText, published)
                bylineText = ""
                published = nil
            }
        case "h1", "h2", "h3", "h4", "h5", "h6":
            finish()
            headingLevel = Int(name.dropFirst())
        case "blockquote":
            finish()
            quoteDepth += 1
        case "ul", "ol":
            finish()
            var next: Int?
            var step = 1
            if name == "ol" {
                let start = attributes["start"].flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                if attributes["reversed"] != nil {
                    step = -1
                    next = start
                } else {
                    next = start ?? 1
                }
            }
            lists.append((next, step, itemDepth, false))
        case "li":
            finish()
            if let last = lists.indices.last {
                // An item left open by a missing `</li>` ends where the next one starts.
                if !lists[last].open { itemDepth += 1 }
                lists[last].open = true
                if let value = attributes["value"].flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }),
                   lists[last].next != nil || lists[last].step == -1 {
                    lists[last].next = value
                }
                itemNumber = lists[last].next
                // Page numbers can be anything an Int holds, so a counter at either end stops
                // numbering rather than overflowing.
                if let number = lists[last].next {
                    let (following, overflow) = number.addingReportingOverflow(lists[last].step)
                    lists[last].next = overflow ? nil : following
                }
            } else {
                itemDepth += 1
                itemNumber = nil
            }
        case "figure":
            finish()
            figureDepth += 1
        case "header":
            finish()
            headerDepth += 1
        case "picture":
            pictureSource = nil
        case "a":
            if let href = attributes["href"],
               let url = URL(string: HTMLText.decodeEntities(href), relativeTo: base)?.absoluteURL,
               ["http", "https"].contains(url.scheme?.lowercased()) {
                anchor = (length + (pendingSpace ? 1 : 0), url.absoluteString)
            }
        default:
            if Self.blockElements.contains(name) { finish() }
        }

        if !selfClosing, captionElement == nil, name == "figcaption" || Self.matches(words, Self.captionWords) {
            finish()
            captionElement = (name, 1)
        } else if let caption = captionElement, caption.name == name, !selfClosing {
            captionElement = (name, caption.depth + 1)
        }
        if !selfClosing, standfirstElement == nil, Self.matches(words, Self.standfirstWords) {
            finish()
            standfirstElement = (name, 1)
        } else if let standfirst = standfirstElement, standfirst.name == name, !selfClosing {
            standfirstElement = (name, standfirst.depth + 1)
        }
    }

    mutating func closeTag(_ name: String) {
        if let date = bylineDate, name == date.name {
            bylineDate = date.depth <= 1 ? nil : (date.name, date.depth - 1)
            if bylineDate == nil, !bylineText.isEmpty, bylineText.last != "\n" { bylineText.append("\n") }
        }
        if let byline = bylineElement {
            if name == byline.name {
                bylineElement = byline.depth <= 1 ? nil : (byline.name, byline.depth - 1)
                if bylineElement == nil { bylineDate = nil }
                if bylineElement == nil, !bylineText.isEmpty, bylineText.last != "\n" { bylineText.append("\n") }
            }
            return
        }
        if let caption = captionElement, caption.name == name {
            if caption.depth <= 1 { finish(); captionElement = nil } else { captionElement = (name, caption.depth - 1) }
        }
        if let standfirst = standfirstElement, standfirst.name == name {
            if standfirst.depth <= 1 { finish(); standfirstElement = nil } else { standfirstElement = (name, standfirst.depth - 1) }
        }
        switch name {
        case "article", "main":
            finish()
            let wasArticle = level == 2
            if let at = sections.lastIndex(of: name) { sections.removeSubrange(at...) }
            if wasArticle && level != 2 { finishArticle() }
        case "h1", "h2", "h3", "h4", "h5", "h6":
            finish()
            headingLevel = nil
        case "blockquote":
            finish()
            quoteDepth = max(0, quoteDepth - 1)
        case "ul", "ol":
            finish()
            // Closing the list closes any item still open in it.
            if let list = lists.popLast() { itemDepth = list.depth }
            itemNumber = nil
        case "li":
            finish()
            if let last = lists.indices.last {
                if lists[last].open { itemDepth = max(0, itemDepth - 1) }
                lists[last].open = false
            } else {
                itemDepth = max(0, itemDepth - 1)
            }
            itemNumber = nil
        case "figure":
            finish()
            figureDepth = max(0, figureDepth - 1)
        case "header":
            finish()
            headerDepth = max(0, headerDepth - 1)
        case "picture":
            pictureSource = nil
        case "a":
            if let anchor, length > anchor.start {
                paragraph.links.append(Item.Link(start: anchor.start, length: length - anchor.start, url: anchor.url))
            }
            anchor = nil
        default:
            if Self.blockElements.contains(name) { finish() }
        }
    }

    mutating func text(_ raw: Substring) {
        if inTitle {
            pageTitle += HTMLText.decodeEntities(String(raw))
            return
        }
        guard ignored == nil else { return }
        let decoded = HTMLText.decodeEntities(String(raw))
        if bylineElement != nil {
            guard bylineDate == nil else { return }
            for character in decoded {
                if character.isWhitespace {
                    if let last = bylineText.last, !last.isWhitespace { bylineText.append(" ") }
                } else {
                    bylineText.append(character)
                }
            }
            return
        }
        for character in decoded {
            if character.isWhitespace {
                pendingSpace = !paragraph.text.isEmpty
            } else {
                if paragraph.text.isEmpty { paragraph.kind = currentKind; paragraph.number = itemNumber }
                if pendingSpace { paragraph.text.append(" "); length += 1; pendingSpace = false }
                paragraph.text.append(character)
                length += character.utf16.count
            }
        }
    }

    var currentKind: Paragraph.Kind? {
        if captionElement != nil { return .caption }
        if let headingLevel { return headingLevel <= 2 ? .heading : .subheading }
        if standfirstElement != nil { return .standfirst }
        if itemDepth > 0 { return .item }
        if quoteDepth > 0 { return .quote }
        return nil
    }

    mutating func finish() {
        if headerDepth > 0, paragraph.kind == nil, !paragraph.text.isEmpty {
            if let metaDescription, ReaderArticle.normalized(paragraph.text) == ReaderArticle.normalized(metaDescription) {
                paragraph.kind = .standfirst
            } else {
                paragraph = Paragraph(text: "", links: [])
            }
        }
        if !paragraph.text.isEmpty {
            let group = level
            if paragraph.kind != .item { paragraph.number = nil }
            if !attachCaption(group: group) {
                candidates[group].append(paragraph)
                if group == 2 { articleLength += length }
            }
        }
        length = 0
        paragraph = Paragraph(text: "", links: [])
        anchor = nil
        pendingSpace = false
    }

    /// A caption, or a credit line straight after a picture, goes under that picture.
    mutating func attachCaption(group: Int) -> Bool {
        guard let last = candidates[group].indices.last, candidates[group][last].kind == .image else { return false }
        let isCaption = paragraph.kind == .caption
            || (paragraph.kind == nil && Self.looksLikeCredit(paragraph.text))
        guard isCaption else { return false }
        var image = candidates[group][last]
        let shift = image.text.isEmpty ? 0 : image.text.utf16.count + 1
        if !image.text.isEmpty { image.text.append(" ") }
        image.text += paragraph.text
        image.links += paragraph.links.map { Item.Link(start: $0.start + shift, length: $0.length, url: $0.url) }
        candidates[group][last] = image
        return true
    }

    static func looksLikeCredit(_ text: String) -> Bool {
        let lower = text.lowercased()
        guard text.split(whereSeparator: \.isWhitespace).count <= 10 else { return false }
        return ["getty images", "photo by", "photo:", "photograph:", "credit:", "image:", "ap photo", "reuters",
                "shutterstock", "imagn", "usa today sports", "©", " via "].contains { lower.contains($0) }
    }

    mutating func finishArticle() {
        if articleLength > bestLength {
            bestArticle = candidates[2]
            bestLength = articleLength
            if outside != nil { bestByline = bylineText; bestPublished = published }
        }
        if let outside {
            bylineText = outside.byline
            published = outside.published
            self.outside = nil
        }
        candidates[2].removeAll(keepingCapacity: false)
        seenImages[2].removeAll()
        articleLength = 0
    }

    // MARK: Pictures

    mutating func imageFound(_ name: String, _ attributes: [String: String]) {
        guard bylineElement == nil else { return }
        if name == "source" {
            if let best = Self.best(fromSrcset: attributes["srcset"] ?? attributes["data-srcset"]) { pictureSource = best }
            return
        }
        let words = Self.words(attributes)
        guard attributes["role"] != "presentation", attributes["aria-hidden"] != "true",
              !Self.matches(words, Self.decorativeImageWords) else { return }
        let width = Self.pixels(attributes["width"]), height = Self.pixels(attributes["height"])
        if let width, width < 120 { return }
        if let height, height < 80 { return }
        let candidates = [
            Self.best(fromSrcset: attributes["srcset"] ?? attributes["data-srcset"] ?? attributes["data-lazy-srcset"]),
            attributes["data-src"], attributes["data-lazy-src"], attributes["data-original"], attributes["data-url"],
            pictureSource, attributes["src"],
        ]
        let base = base
        guard let url = candidates.compactMap({ $0.flatMap { Self.contentImage($0, base: base) } }).first,
              seenImages[level].insert(url).inserted else { return }
        finish()
        let alt = attributes["alt"].map { HTMLText.decodeEntities($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        // One size alone says nothing about the shape, so keep both or neither.
        let sized = width != nil && height != nil
        let image = ReaderArticle.Image(url: url, width: sized ? width : nil, height: sized ? height : nil, alt: alt?.isEmpty == false ? alt : nil)
        self.candidates[level].append(Paragraph(text: "", links: [], kind: .image, image: image))
    }

    /// An address that can be the article's own picture: not a tracker,
    /// an ad, an inline data blob or a vector logo.
    static func contentImage(_ raw: String, base: URL?) -> String? {
        let value = HTMLText.decodeEntities(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.lowercased().hasPrefix("data:"),
              let url = URL(string: value, relativeTo: base)?.absoluteURL,
              ["http", "https"].contains(url.scheme?.lowercased()),
              let host = url.host?.lowercased() else { return nil }
        let path = url.path.lowercased()
        if path.hasSuffix(".svg") || path.hasSuffix(".ico") { return nil }
        // Whole parts of the name only, so t.co doesn't catch static01.nyt.com.
        let parts = "." + host.replacingOccurrences(of: "-", with: ".") + "."
        if trackerHosts.contains(where: { parts.contains("." + $0 + ".") }) { return nil }
        if trackerPaths.contains(where: { path.contains($0) }) { return nil }
        var https = URLComponents(url: url, resolvingAgainstBaseURL: true)
        if https?.scheme == "http" { https?.scheme = "https" }
        return https?.url?.absoluteString ?? url.absoluteString
    }

    /// From a srcset, the smallest picture at least 1,200 wide, else the widest.
    static func best(fromSrcset srcset: String?) -> String? {
        guard let srcset, !srcset.isEmpty else { return nil }
        var choices: [(url: String, width: Double)] = []
        // Each candidate is an address then an optional descriptor, ended by a comma. An
        // address may hold commas itself, so only a comma after the descriptor (or one that
        // ends the address) closes a candidate, whatever space follows it.
        var rest = Substring(srcset)
        while true {
            rest = rest.drop { $0.isWhitespace || $0 == "," }
            guard !rest.isEmpty else { break }
            var url = rest.prefix { !$0.isWhitespace }
            rest = rest.dropFirst(url.count)
            var descriptor: Substring = ""
            if url.hasSuffix(",") {
                while url.hasSuffix(",") { url = url.dropLast() }
            } else {
                descriptor = rest.prefix { $0 != "," }
                rest = rest.dropFirst(descriptor.count)
            }
            guard !url.isEmpty else { continue }
            var width = 1.0
            if let value = descriptor.split(whereSeparator: \.isWhitespace).first {
                if value.hasSuffix("w") { width = Double(value.dropLast()) ?? 1 }
                else if value.hasSuffix("x") { width = (Double(value.dropLast()) ?? 1) * 1000 }
            }
            choices.append((String(url), width))
        }
        let large = choices.filter { $0.width >= 1200 }.min { $0.width < $1.width }
        return (large ?? choices.max { $0.width < $1.width })?.url
    }

    static func pixels(_ value: String?) -> Int? {
        guard let value else { return nil }
        let digits = value.trimmingCharacters(in: .whitespaces).prefix { $0.isNumber }
        return Int(digits)
    }

    // MARK: Head

    mutating func readMeta(_ body: Substring) {
        let attributes = FeedDiscovery.attributes(of: body)
        guard let content = attributes["content"].map({ HTMLText.decodeEntities($0).trimmingCharacters(in: .whitespacesAndNewlines) }),
              !content.isEmpty else { return }
        switch (attributes["property"] ?? attributes["name"] ?? "").lowercased() {
        case "og:title", "twitter:title": if metaTitle == nil { metaTitle = content }
        case "og:description", "description", "twitter:description": if metaDescription == nil { metaDescription = content }
        case "author", "article:author": if metaAuthor == nil, !content.hasPrefix("http") { metaAuthor = content }
        case "article:published_time", "datepublished": if metaPublished == nil { metaPublished = Self.date(content) }
        default: break
        }
    }

    static func date(_ value: String?) -> Date? {
        guard let value = value?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        let full = ISO8601DateFormatter()
        full.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = full.date(from: value) { return date }
        full.formatOptions = [.withInternetDateTime]
        return full.date(from: value)
    }

    // MARK: Tidy

    func tidy(_ found: [Paragraph]) -> ReaderArticle? {
        var blocks = found
        let titles = [metaTitle, pageTitle.trimmingCharacters(in: .whitespacesAndNewlines)].compactMap { $0 }.filter { !$0.isEmpty }

        // The headline, and the section label or breadcrumbs above it, are
        // the page's own heading; pictures above it stay.
        if let headline = blocks.prefix(12).firstIndex(where: { block in
            block.kind == .heading && titles.contains { ReaderArticle.sameTitle(block.text, $0) }
        }) {
            blocks = blocks[...headline].filter { $0.kind == .image } + blocks[(headline + 1)...]
        }

        var byline = Self.cleanByline(bylineText.split(separator: "\n").map(String.init))
        var kept: [Paragraph] = []
        var bodyStarted = false
        for var block in blocks {
            let words = block.text.split(whereSeparator: \.isWhitespace).count
            if block.kind == .image { kept.append(block); continue }
            if Self.isAdLabel(block.text) { continue }
            if block.kind == nil || block.kind == .standfirst, !bodyStarted, words <= 10 {
                if byline == nil, let name = Self.cleanByline([block.text]), block.text.lowercased().hasPrefix("by ") {
                    byline = name
                    continue
                }
                if block.text.lowercased().hasPrefix("by "), words <= 8 { continue }
                if Self.looksLikeDate(block.text) { continue }
            }
            // Page furniture made only of links (a story stream, "see all updates") sits above the
            // article's first real paragraph. Inside the body, and in lists, links are the content.
            if !bodyStarted, block.kind == nil || block.kind == .standfirst, Self.isMostlyLink(block), words <= 15 {
                // A short label just before a run of links ("Part of", "More") goes too.
                if let previous = kept.last, previous.kind == nil, Self.isLabel(previous.text) { kept.removeLast() }
                continue
            }
            if let byline, block.kind == nil || block.kind == .standfirst,
               [" is ", " has ", " covers ", " writes "].contains(where: { block.text.hasPrefix(byline + $0) }) {
                continue
            }
            if !bodyStarted, kept.allSatisfy({ $0.kind == .image }), block.kind == nil || block.kind == .heading,
               let description = metaDescription, ReaderArticle.normalized(block.text) == ReaderArticle.normalized(description) {
                block.kind = .standfirst
            }
            if block.kind == nil && words >= 20 { bodyStarted = true }
            kept.append(block)
        }
        guard kept.contains(where: { $0.kind != .image }) else { return nil }
        return ReaderArticle(paragraphs: kept, byline: byline ?? metaAuthor, published: published ?? metaPublished)
    }

    static func cleanByline(_ lines: [String]) -> String? {
        for line in lines {
            // Separators left between the name and a date ("Jane Doe · ") go too.
            var name = line.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "·•|,–-/")))
            if name.lowercased().hasPrefix("by ") { name = String(name.dropFirst(3)).trimmingCharacters(in: .whitespaces) }
            if name.lowercased().hasPrefix("written by ") { name = String(name.dropFirst(11)).trimmingCharacters(in: .whitespaces) }
            guard !name.isEmpty, name.count <= 80, !looksLikeDate(name) else { continue }
            return name
        }
        return nil
    }

    static func isAdLabel(_ text: String) -> Bool {
        ["advertisement", "ad", "sponsored", "story continues below advertisement", "skip advertisement",
         "continue reading below", "article continues below"].contains(text.lowercased().trimmingCharacters(in: .whitespaces))
    }

    /// A few words with no sentence in them, like "Part Of" or "More".
    static func isLabel(_ text: String) -> Bool {
        let words = text.split(whereSeparator: \.isWhitespace).count
        guard words <= 3, let last = text.last else { return false }
        return !".!?:\"”’)".contains(last)
    }

    static func isMostlyLink(_ block: Paragraph) -> Bool {
        let total = block.text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.punctuationCharacters.contains($0) }.count
        guard total > 0, !block.links.isEmpty else { return false }
        let utf16 = Array(block.text.utf16)
        var linked = Set<Int>()
        for link in block.links where link.start >= 0 && link.start + link.length <= utf16.count {
            for i in link.start..<(link.start + link.length) { linked.insert(i) }
        }
        var linkedCount = 0
        var offset = 0
        for scalar in block.text.unicodeScalars {
            if !CharacterSet.whitespacesAndNewlines.contains(scalar) && !CharacterSet.punctuationCharacters.contains(scalar), linked.contains(offset) {
                linkedCount += 1
            }
            offset += String(scalar).utf16.count
        }
        return Double(linkedCount) >= Double(total) * 0.85
    }

    static func looksLikeDate(_ text: String) -> Bool {
        let lower = text.lowercased()
        guard text.split(whereSeparator: \.isWhitespace).count <= 10,
              !lower.hasSuffix(".") || lower.hasSuffix("a.m.") || lower.hasSuffix("p.m.") else { return false }
        let patterns = [
            #"(?i)\b(jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*\.?\s+\d{1,2}(st|nd|rd|th)?,?\s+\d{4}"#,
            #"(?i)\b\d{1,2}\s+(jan|feb|mar|apr|may|jun|jul|aug|sep|sept|oct|nov|dec)[a-z]*\.?,?\s+\d{4}"#,
            #"\b\d{4}-\d{2}-\d{2}\b"#,
            #"(?i)^(updated|published|posted)\b"#,
        ]
        return patterns.contains { text.range(of: $0, options: .regularExpression) != nil }
    }
}
