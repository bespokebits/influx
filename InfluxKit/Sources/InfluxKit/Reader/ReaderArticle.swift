import Foundation

/// The native Reader stores words and web links. It never executes page markup.
public struct ReaderArticle: Codable, Sendable, Hashable {
    public struct Paragraph: Codable, Sendable, Hashable {
        public var text: String
        public var links: [Item.Link]
    }

    public var paragraphs: [Paragraph]

    public var minutes: Int {
        let words = paragraphs.reduce(0) { $0 + $1.text.split(whereSeparator: \.isWhitespace).count }
        return max(1, (words + 219) / 220)
    }

    /// Prefer the article element, then main, then paragraphs in the body.
    /// Ignore site furniture even when it is nested inside the article.
    static func extract(_ html: String, base: URL?) -> Self? {
        var candidates = [[Paragraph]](repeating: [], count: 3)
        var bestArticle = [Paragraph]()
        var bestLength = 0
        var articleLength = 0
        var sections: [String] = []
        var ignored: String?
        var paragraph = Paragraph(text: "", links: [])
        var length = 0
        var anchor: (start: Int, url: String)?
        var pendingSpace = false
        var index = html.startIndex
        var level: Int { sections.contains("article") ? 2 : sections.isEmpty ? 0 : 1 }
        func finish() {
            if !paragraph.text.isEmpty {
                let group = level
                candidates[group].append(paragraph)
                if group == 2 { articleLength += length }
            }
            length = 0
            paragraph = Paragraph(text: "", links: [])
            anchor = nil
            pendingSpace = false
        }
        func finishArticle() {
            if articleLength > bestLength {
                bestArticle = candidates[2]
                bestLength = articleLength
            }
            candidates[2].removeAll(keepingCapacity: false)
            articleLength = 0
        }
        while index < html.endIndex {
            let rest = html[index...]
            if rest.hasPrefix("<!--") {
                index = rest.range(of: "-->")?.upperBound ?? html.endIndex
                continue
            }
            if rest.first == "<", let next = rest.dropFirst().first, next.isLetter || "/!?".contains(next) {
                guard let end = endOfTag(in: rest) else { break }
                let tag = rest[rest.index(after: index)..<end]
                index = html.index(after: end)
                let closing = tag.first == "/"
                let name = tag.dropFirst(closing ? 1 : 0).prefix { $0.isLetter || $0.isNumber }.lowercased()
                if let skip = ignored {
                    if closing && name == skip { ignored = nil }
                    continue
                }
                if !closing && ["head","script","style","nav","footer","aside","form","noscript","svg","template","header"].contains(name) {
                    ignored = name
                } else if name == "article" || name == "main" {
                    finish()
                    if closing {
                        let wasArticle = level == 2
                        if let at = sections.lastIndex(of: name) { sections.removeSubrange(at...) }
                        if wasArticle && level != 2 { finishArticle() }
                    } else if sections.count < 32 { sections.append(name) }
                } else if ["p","div","li","section","blockquote","br","h1","h2","h3","h4","figcaption"].contains(name) {
                    finish()
                } else if name == "a" {
                    if closing {
                        if let anchor, length > anchor.start {
                            paragraph.links.append(Item.Link(start: anchor.start, length: length - anchor.start, url: anchor.url))
                        }
                        anchor = nil
                    } else if let href = FeedDiscovery.attributes(of: tag.dropFirst(name.count))["href"],
                              let url = URL(string: HTMLText.decodeEntities(href), relativeTo: base)?.absoluteURL,
                              ["http","https"].contains(url.scheme?.lowercased()) {
                        anchor = (length + (pendingSpace ? 1 : 0), url.absoluteString)
                    }
                }
            } else {
                let end = html[html.index(after: index)...].firstIndex(of: "<") ?? html.endIndex
                if ignored == nil {
                    let decoded = HTMLText.decodeEntities(String(html[index..<end]))
                    for character in decoded {
                        if character.isWhitespace {
                            pendingSpace = !paragraph.text.isEmpty
                        } else {
                            if pendingSpace { paragraph.text.append(" "); length += 1; pendingSpace = false }
                            paragraph.text.append(character)
                            length += character.utf16.count
                        }
                    }
                }
                index = end
            }
        }
        finish()
        finishArticle()
        if !bestArticle.isEmpty { return Self(paragraphs: bestArticle) }
        guard let paragraphs = candidates.reversed().first(where: { !$0.isEmpty }) else { return nil }
        return Self(paragraphs: paragraphs)
    }

    /// A quoted attribute may contain a literal closing angle bracket.
    private static func endOfTag(in rest: Substring) -> String.Index? {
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
