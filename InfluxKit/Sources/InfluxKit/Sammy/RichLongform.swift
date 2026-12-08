import Foundation

/// A long-form body (`longform`, contract version 11): the full text of a
/// post that is a long-form article, which the source opens from its link
/// card as a page the Reader can't read. Only a thread's focus carries one,
/// so it is read with the thread and shown in the Reader, never stored
/// (ADR 0031).
extension RichFeedPage {
    static let maxLongformTitleLength = 300
    static let maxLongformBlocks = 1000
    static let maxLongformTextLength = 20_000
    static let maxLongformLinks = 100
    static let maxLongformURLLength = 2048

    struct Longform: Sendable, Hashable {
        struct Block: Sendable, Hashable {
            enum Kind: String, Sendable, Hashable {
                case paragraph, heading, subheading, quote, item, numbered, code
            }

            var kind: Kind
            var text: String
            /// In UTF-16 code units of `text`, sorted and never overlapping.
            var links: [Item.Link]
        }

        var title: String
        var blocks: [Block]
    }

    /// A long-form body as sent. Each block and link is read on its own, so
    /// one this build can't read is left out and the rest stay.
    struct RawLongform: Decodable {
        struct RawBlock: Decodable {
            var kind: String
            var text: String
            var links: [Lenient<RawLongformLink>]?
        }

        struct RawLongformLink: Decodable {
            var start: Int
            var length: Int
            var url: String
        }

        var title: String
        var blocks: [Lenient<RawBlock>]
    }

    /// The body, or nil when nothing of it can be shown: a title that is
    /// blank or too long, or no block left. Past that it is read leniently,
    /// since it never replaces the post: a block of a kind this build
    /// doesn't know, with empty or over-long text, or with a line break
    /// where only a paragraph or code may have one, is left out; so is a
    /// link outside its text, overlapping the one before it, or not a safe
    /// https URL. Blocks and links past the contract's counts are cut.
    static func longform(_ raw: RawLongform) -> Longform? {
        let title = raw.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, raw.title.unicodeScalars.count <= maxLongformTitleLength else { return nil }
        var blocks: [Longform.Block] = []
        for entry in raw.blocks.prefix(maxLongformBlocks) {
            guard let block = entry.value, let kind = Longform.Block.Kind(rawValue: block.kind),
                  (1...maxLongformTextLength).contains(block.text.unicodeScalars.count),
                  !block.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  kind == .paragraph || kind == .code || !block.text.contains(where: \.isNewline) else { continue }
            blocks.append(Longform.Block(kind: kind, text: block.text, links: longformLinks(block.links ?? [], in: block.text)))
        }
        guard !blocks.isEmpty else { return nil }
        return Longform(title: raw.title, blocks: blocks)
    }

    /// The links that fit the contract, in order: each inside the text,
    /// none overlapping one kept before it.
    private static func longformLinks(_ raw: [Lenient<RawLongform.RawLongformLink>], in text: String) -> [Item.Link] {
        let length = text.utf16.count
        var links: [Item.Link] = []
        for entry in raw.prefix(maxLongformLinks) {
            guard let link = entry.value, link.start >= 0, link.length >= 1,
                  link.start <= length - link.length, link.start >= (links.last.map { $0.start + $0.length } ?? 0),
                  link.url.utf16.count <= maxLongformURLLength, isSafeHTTPS(link.url) else { continue }
            links.append(Item.Link(start: link.start, length: link.length, url: link.url))
        }
        return links
    }
}

extension ReaderArticle {
    /// A long-form body as the Reader shows it, by `byline` at `published`:
    /// its title as the first heading (left out under a page headline that
    /// repeats it, as `blocks(under:)` does), then each block by its kind.
    /// A run of numbered items is numbered from 1, and code is body text
    /// with its line breaks.
    static func longform(_ longform: RichFeedPage.Longform, byline: String?, published: Date?) -> ReaderArticle {
        var paragraphs = [Paragraph(text: longform.title, links: [], kind: .heading)]
        var number = 0
        for block in longform.blocks {
            number = block.kind == .numbered ? number + 1 : 0
            let kind: Paragraph.Kind? = switch block.kind {
            case .paragraph, .code: nil
            case .heading: .heading
            case .subheading: .subheading
            case .quote: .quote
            case .item, .numbered: .item
            }
            paragraphs.append(Paragraph(text: block.text, links: block.links, kind: kind, number: block.kind == .numbered ? number : nil))
        }
        return ReaderArticle(paragraphs: paragraphs, byline: byline, published: published)
    }
}
