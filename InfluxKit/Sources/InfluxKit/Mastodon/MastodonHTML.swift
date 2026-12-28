import Foundation

/// Turns the HTML Mastodon sends for a status into the plain text a row
/// shows. Mastodon's HTML is a small, sanitized subset: paragraphs, line
/// breaks, links, and spans. Links to long URLs carry `invisible` spans for
/// the parts hidden from display and an `ellipsis` span for the part shown
/// shortened, so those become `…`, as on the web.
enum MastodonHTML {
    static func text(_ html: String) -> String {
        textAndLinks(html).text
    }

    /// The plain text, and where each link sits in it: web links, mentions
    /// and hashtags, each with the address its anchor goes to.
    static func textAndLinks(_ html: String) -> (text: String, links: [Item.Link]) {
        // The status is read once, whatever it holds: nothing below
        // looks again at text already read, or counts what is already
        // written.
        var output = ""
        // The length of `output` in UTF-16, kept as it grows.
        var length = 0
        var links: [Item.Link] = []
        // Where the open anchor's text starts, in UTF-16, and where it goes.
        var anchor: (start: Int, href: String)?
        // Each open span: whether it hides its text, or ends in an ellipsis.
        var spans: [(hidden: Bool, ellipsis: Bool)] = []
        // How many of the open spans hide their text.
        var hiding = 0
        var hidden: Bool { hiding > 0 }
        // Whether a ">" is still ahead: once a search finds none, no later
        // one would.
        var closeAhead = true
        var index = html.startIndex

        func write(_ text: String) {
            output += text
            length += text.utf16.count
        }

        func newlines(_ count: Int) {
            guard !output.isEmpty else { return }
            let have = output.suffix(count).reversed().prefix { $0 == "\n" }.count
            if have < count {
                write(String(repeating: "\n", count: count - have))
            }
        }

        while index < html.endIndex {
            if html[index] == "<", closeAhead {
                guard let close = html[index...].firstIndex(of: ">") else {
                    closeAhead = false
                    continue
                }
                let tag = html[html.index(after: index)..<close]
                index = html.index(after: close)
                let isClosing = tag.hasPrefix("/")
                let name = tag.drop { $0 == "/" }.prefix { $0.isLetter || $0.isNumber }.lowercased()
                switch (name, isClosing) {
                case ("br", _):
                    if !hidden { write("\n") }
                case ("p", _), ("blockquote", _), ("li", _):
                    newlines(2)
                case ("span", false):
                    let classes = attribute("class", in: tag)?.split(whereSeparator: \.isWhitespace) ?? []
                    let span = (hidden: classes.contains("invisible"), ellipsis: classes.contains("ellipsis"))
                    spans.append(span)
                    if span.hidden { hiding += 1 }
                case ("span", true):
                    if let span = spans.popLast() {
                        if span.hidden { hiding -= 1 }
                        if span.ellipsis, !hidden { write("…") }
                    }
                case ("a", false):
                    if let href = attribute("href", in: tag).map({ text(String($0)) }), isWebURL(href) {
                        anchor = (length, href)
                    }
                case ("a", true):
                    if let open = anchor, length > open.start {
                        links.append(Item.Link(start: open.start, length: length - open.start, url: open.href))
                    }
                    anchor = nil
                default:
                    break
                }
            } else if html[index] == "&", let end = html[index...].prefix(12).firstIndex(of: ";"),
                      let decoded = entity(html[html.index(after: index)..<end]) {
                if !hidden { write(decoded) }
                index = html.index(after: end)
            } else {
                if !hidden { write(String(html[index])) }
                index = html.index(after: index)
            }
        }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        // Trimming moves the text back by what it took off the front.
        let lead = length - output.drop { $0.isWhitespace || $0.isNewline }.utf16.count
        let trimmedLength = trimmed.utf16.count
        let placed = links.compactMap { link -> Item.Link? in
            let start = max(0, link.start - lead)
            let end = min(trimmedLength, link.start + link.length - lead)
            return end > start ? Item.Link(start: start, length: end - start, url: link.url) : nil
        }
        return (trimmed, placed)
    }

    /// The links a status's text makes to the web, in order: not mentions,
    /// hashtags or the quote of another post.
    static func links(_ html: String) -> [String] {
        var links: [String] = []
        var listed = Set<String>()
        var index = html.startIndex
        // Each "<" is looked at once. A search for "<a " in the text that
        // is left can cost that text's length each time, whatever it finds.
        while let open = html[index...].firstIndex(of: "<") {
            let name = html[html.index(after: open)...].prefix(2)
            guard name.count == 2, name.first == "a" || name.first == "A", name.last?.isWhitespace == true else {
                index = html.index(after: open)
                continue
            }
            guard let close = html[open...].firstIndex(of: ">") else { break }
            let tag = html[html.index(after: open)..<close]
            index = close
            let classes = attribute("class", in: tag)?.split(whereSeparator: \.isWhitespace) ?? []
            let rel = attribute("rel", in: tag)?.split(whereSeparator: \.isWhitespace) ?? []
            guard !classes.contains(where: { ["mention", "hashtag", "u-url", "quote-inline"].contains($0) }),
                  !rel.contains("tag"),
                  let href = attribute("href", in: tag).map({ text(String($0)) }),
                  isWebURL(href) else { continue }
            if listed.insert(href).inserted { links.append(href) }
        }
        return links
    }

    private static func isWebURL(_ href: String) -> Bool {
        let lower = href.prefix(8).lowercased()
        return lower.hasPrefix("https://") || lower.hasPrefix("http://")
    }

    /// Reads the value of HTML attribute `name` (lowercase) from `tag` (the
    /// contents between `<` and `>`), in a single pass. Matches whole
    /// attribute names case-insensitively and accepts double-quoted,
    /// single-quoted, or unquoted values.
    private static func attribute(_ name: String, in tag: Substring) -> Substring? {
        var i = tag.startIndex
        while i < tag.endIndex, !tag[i].isWhitespace {
            i = tag.index(after: i)
        }
        while i < tag.endIndex {
            while i < tag.endIndex, tag[i].isWhitespace {
                i = tag.index(after: i)
            }
            if i == tag.endIndex || tag[i] == "/" { break }
            let nameStart = i
            while i < tag.endIndex, !tag[i].isWhitespace, tag[i] != "=", tag[i] != "/" {
                i = tag.index(after: i)
            }
            let attrName = tag[nameStart..<i]
            while i < tag.endIndex, tag[i].isWhitespace {
                i = tag.index(after: i)
            }
            guard i < tag.endIndex, tag[i] == "=" else { continue }
            i = tag.index(after: i)
            while i < tag.endIndex, tag[i].isWhitespace {
                i = tag.index(after: i)
            }
            guard i < tag.endIndex else { break }
            let value: Substring
            let quote = tag[i]
            if quote == "\"" || quote == "'" {
                i = tag.index(after: i)
                let valStart = i
                while i < tag.endIndex, tag[i] != quote {
                    i = tag.index(after: i)
                }
                value = tag[valStart..<i]
                if i < tag.endIndex { i = tag.index(after: i) }
            } else {
                let valStart = i
                while i < tag.endIndex, !tag[i].isWhitespace {
                    i = tag.index(after: i)
                }
                value = tag[valStart..<i]
            }
            if attrName.lowercased() == name {
                return value
            }
        }
        return nil
    }

    private static func entity(_ name: Substring) -> String? {
        switch name {
        case "amp": return "&"
        case "lt": return "<"
        case "gt": return ">"
        case "quot": return "\""
        case "apos": return "'"
        case "nbsp": return "\u{A0}"
        default:
            let number: UInt32?
            if name.hasPrefix("#x") || name.hasPrefix("#X") {
                number = UInt32(name.dropFirst(2), radix: 16)
            } else if name.hasPrefix("#") {
                number = UInt32(name.dropFirst())
            } else {
                number = nil
            }
            return number.flatMap(Unicode.Scalar.init).map { String(Character($0)) }
        }
    }
}
