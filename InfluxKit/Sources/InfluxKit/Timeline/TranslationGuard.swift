import Foundation

/// Hide exact spans from the engine, then require a one-to-one match.
/// Even a well-formed new URL without a corresponding link is a failure.
public struct TranslationGuard: Sendable {
    private static let tokens = try! NSRegularExpression(pattern:
        #"(?i)```[\s\S]*?```|`[^`]*`|\b(?:[a-z][a-z0-9+.-]*://|mailto:|tel:)[^\s<>]+|\b(?:\w+\.)*\w+\([^()\n]*\)|(?:[\p{L}\d_-]+\.)+[\p{L}]{2,}(?:/[^\s<>]*)?|[@#][\p{L}\p{M}\d_]+(?:[.@-][\p{L}\p{M}\d_]+)*|\b\w+\[\d+\]"#)
    // A code fragment without clear boundaries cannot be masked safely.
    // Reject it on either side instead of guessing how far it extends.
    private static let code = try! NSRegularExpression(pattern:
        #"(?m)(?:\b(?:let|var|const|func|def|import|class|struct)\s+\w+\s*(?:[=:(\{]|⟦)|\w\s*(?:==|!=|:=|=>|->|\+=|&&|\|\|)|\w\s*=\s*\S|[{}]|</?[a-zA-Z][^>]*>)"#)
    private static let marker = try! NSRegularExpression(pattern: #"⟦(\d+)⟧"#)
    private let original: String
    private let parts: [(text: String, url: String?)]
    public let masked: String

    private static func matches(_ text: String) -> [NSRange] {
        tokens.matches(in: text, range: NSRange(location: 0, length: text.utf16.count)).map(\.range)
    }

    private static func hasCode(_ text: String) -> Bool {
        code.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
    }

    public init?(_ text: String, links: [Item.Link] = []) {
        guard !text.contains("⟦"), !text.contains("⟧") else { return nil }
        let source = text as NSString
        var spans: [(NSRange, String?)] = []
        for link in links {
            guard link.start >= 0, link.length > 0, link.start <= source.length,
                  link.length <= source.length - link.start else { return nil }
            let range = NSRange(location: link.start, length: link.length)
            guard Range(range, in: text) != nil else { return nil }
            spans.append((range, link.url))
        }
        for range in Self.matches(text) {
            if spans.contains(where: { NSIntersectionRange($0.0, range) == range }) { continue }
            spans.append((range, nil))
        }
        var cursor = 0, output = ""
        var pieces: [(String, String?)] = []
        for (range, url) in spans.sorted(by: { $0.0.location < $1.0.location }) {
            guard range.location >= cursor else { return nil }
            output += source.substring(with: NSRange(location: cursor, length: range.location - cursor))
            output += "⟦\(pieces.count)⟧"
            pieces.append((source.substring(with: range), url))
            cursor = NSMaxRange(range)
        }
        output += source.substring(from: cursor)
        guard !output.contains("`"), !Self.hasCode(output) else { return nil }
        original = text
        parts = pieces
        masked = output
    }

    public func restored(_ result: String) -> TranslatedText? {
        guard !Self.hasCode(result) else { return nil }
        let string = result as NSString
        var seen = Set<Int>()
        var cursor = 0, output = ""
        var links: [Item.Link] = []
        for token in Self.marker.matches(in: result, range: NSRange(location: 0, length: string.length)) {
            guard let n = Int(string.substring(with: token.range(at: 1))), parts.indices.contains(n),
                  seen.insert(n).inserted else { return nil }
            output += string.substring(with: NSRange(location: cursor, length: token.range.location - cursor))
            let part = parts[n]
            if let url = part.url {
                links.append(.init(start: output.utf16.count, length: part.text.utf16.count, url: url))
            }
            output += part.text
            cursor = NSMaxRange(token.range)
        }
        output += string.substring(from: cursor)
        guard seen.count == parts.count, !output.contains("⟦"), !output.contains("⟧"),
              !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        func inventory(_ value: String) -> [Data] {
            Self.matches(value).map { Data((value as NSString).substring(with: $0).utf8) }
                .sorted { $0.lexicographicallyPrecedes($1) }
        }
        guard inventory(original) == inventory(output),
              output.filter({ $0 == "`" }).count == original.filter({ $0 == "`" }).count else { return nil }
        return TranslatedText(body: output, links: links)
    }
}
