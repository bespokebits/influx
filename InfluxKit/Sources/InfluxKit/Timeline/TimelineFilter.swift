import Foundation

/// Hides rows that match the reader's filters. It runs on the rows the
/// store reads, before the timeline lays anything out, so a hidden row never
/// takes space on screen and adding a filter never moves what is shown.
public struct TimelineFilter: Sendable {
    private let keywords: [String]
    private let expressions: [NSRegularExpression]
    private let authors: Set<String>

    /// A filter made of `filters`, skipping any that are switched off and
    /// any regular expression that doesn't compile, which hides nothing.
    public init(_ filters: [ContentFilter]) {
        var keywords: [String] = []
        var expressions: [NSRegularExpression] = []
        var authors = Set<String>()
        for filter in filters where filter.isEnabled {
            switch filter.match {
            case .keyword:
                let folded = Self.fold(filter.pattern.trimmingCharacters(in: .whitespacesAndNewlines))
                if !folded.isEmpty { keywords.append(folded) }
            case .regex:
                if let expression = Self.expression(filter.pattern) { expressions.append(expression) }
            case .author:
                if let author = Self.author(filter.pattern) { authors.insert(author) }
            }
        }
        self.keywords = keywords
        self.expressions = expressions
        self.authors = authors
    }

    /// Whether the filter hides nothing.
    public var isEmpty: Bool { keywords.isEmpty && expressions.isEmpty && authors.isEmpty }

    /// Whether it hides everything by the author with this handle, which
    /// only the opened thread asks: its posts were never timeline rows.
    public func hides(author handle: String) -> Bool {
        !authors.isEmpty && Self.author(handle).map(authors.contains) == true
    }

    /// A handle as filters compare it: whatever its case, and with or
    /// without the @ in front.
    static func author(_ handle: String) -> String? {
        let name = handle.trimmingCharacters(in: .whitespacesAndNewlines).drop { $0 == "@" }
        return name.isEmpty ? nil : name.lowercased()
    }

    /// How long one regular expression may spend matching over one read of
    /// the timeline. A pattern such as `(a+)+$` can take exponential time
    /// on text that nearly matches; past this budget it stops hiding
    /// anything for the rest of the read, so a filter can't stall the
    /// timeline however it is written.
    public static let expressionBudget: Duration = .milliseconds(50)

    /// `rows` without the ones the filter hides, in the same order. A post
    /// that quotes a hidden author stays, without the quote.
    public func apply(to rows: [TimelineRow]) -> [TimelineRow] {
        guard !isEmpty else { return rows }
        var budgets = Budgets(count: expressions.count)
        let shown = rows.filter { !hides($0, budgets: &budgets) }
        guard !authors.isEmpty else { return shown }
        return shown.map { row in
            guard let quote = row.quote, hides(author: quote.authorHandle) else { return row }
            var row = row
            row.quote = nil
            return row
        }
    }

    /// Whether `row` matches any keyword or expression. Keywords match
    /// whole words, ignoring case and accents, so "cat" hides "Cat!" but not
    /// "category"; a phrase matches as written, words in order. Expressions
    /// ignore case. Both look at the row's headline, text, link card title
    /// and quoted post, the words the reader sees. An author hides the
    /// posts they wrote, whoever boosted them.
    public func hides(_ row: TimelineRow) -> Bool {
        var budgets = Budgets(count: expressions.count)
        return hides(row, budgets: &budgets)
    }

    /// What each expression has left of `expressionBudget` in one read.
    private struct Budgets {
        var remaining: [Duration]

        init(count: Int) {
            remaining = Array(repeating: TimelineFilter.expressionBudget, count: count)
        }
    }

    private func hides(_ row: TimelineRow, budgets: inout Budgets) -> Bool {
        hides(author: row.kind == .post ? row.authorHandle : "")
            || hides([row.title, row.body, row.linkCard?.title, row.quote?.body], budgets: &budgets)
    }

    /// A single pass over a view's text, with its own expression budgets.
    /// The Desk reads several views together, without building display rows.
    func matcher() -> (_ author: String, _ fields: [String?]) -> Bool {
        var budgets = Budgets(count: expressions.count)
        return { hides(author: $0) || hides($1, budgets: &budgets) }
    }

    private func hides(_ fields: [String?], budgets: inout Budgets) -> Bool {
        let texts = fields.compactMap { $0 }.filter { !$0.isEmpty }
        if !keywords.isEmpty {
            let folded = texts.map(Self.fold)
            if keywords.contains(where: { keyword in folded.contains { Self.contains(word: keyword, in: $0) } }) {
                return true
            }
        }
        for (index, expression) in expressions.enumerated() where budgets.remaining[index] > .zero {
            for text in texts where Self.matches(expression, text, budget: &budgets.remaining[index]) {
                return true
            }
        }
        return false
    }

    /// Whether `expression` matches `text`, giving up, as no match, once
    /// `budget` is spent. Progress reports arrive while a long match runs,
    /// so a runaway match is stopped partway through, not after.
    private static func matches(_ expression: NSRegularExpression, _ text: String, budget: inout Duration) -> Bool {
        let clock = ContinuousClock()
        let start = clock.now
        let deadline = start.advanced(by: budget)
        var found = false
        expression.enumerateMatches(in: text, options: [.reportProgress], range: NSRange(text.startIndex..., in: text)) { result, _, stop in
            if result != nil {
                found = true
                stop.pointee = true
            } else if clock.now >= deadline {
                stop.pointee = true
            }
        }
        budget -= start.duration(to: clock.now)
        return found
    }

    /// The expression for `pattern`, matched ignoring case, or nil when it
    /// isn't a valid regular expression; the filter screen says so before
    /// saving one.
    public static func expression(_ pattern: String) -> NSRegularExpression? {
        guard !pattern.isEmpty else { return nil }
        return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }

    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// Whether `word` appears in `text` with no letter or digit running
    /// straight on from either end. A leading `#` or `@` also requires a
    /// non-word boundary before it, outside a web address, so tags and
    /// handles don't match URL fragments, email addresses, or Mastodon
    /// instance domains.
    static func contains(word: String, in text: String) -> Bool {
        let first = word.unicodeScalars.first.map { isWordScalar($0) || $0 == "@" || $0 == "#" } ?? false
        let last = word.unicodeScalars.last.map(isWordScalar) ?? false
        var searchStart = text.startIndex
        while let found = text.range(of: word, range: searchStart..<text.endIndex) {
            let before = found.lowerBound == text.startIndex ? nil : text.unicodeScalars[text.unicodeScalars.index(before: found.lowerBound)]
            let after = found.upperBound == text.endIndex ? nil : text.unicodeScalars[found.upperBound]
            let startsClean = !first || before.map { !isWordScalar($0) } ?? true
            let endsClean = !last || after.map { !isWordScalar($0) } ?? true
            if startsClean, endsClean, !isTagInAddress(word, in: text, at: found.lowerBound) { return true }
            searchStart = text.index(after: found.lowerBound)
        }
        return false
    }

    /// Whether `word`, found at `index`, is a tag or handle that is only
    /// part of a web address there, as in "https://example.com/page/#swift",
    /// with or without the scheme. Tags set apart by slashes, as in
    /// "#swift/#ios", are not.
    public static func isTagInAddress(_ word: String, in text: String, at index: String.Index) -> Bool {
        guard word.hasPrefix("#") || word.hasPrefix("@") else { return false }
        let run = text[..<index].unicodeScalars.suffix(longestAddress).reversed().prefix { !endsAddress($0) }.reversed()
        var before = String.UnicodeScalarView()
        before.append(contentsOf: run)
        let address = String(before)
        if address.contains("://") { return true }
        guard let end = address.firstIndex(where: { $0 == "/" || $0 == "?" }) else { return false }
        // Without a scheme, what comes first must be a host: "example.com".
        let host = address[..<end].drop { "([{'".contains($0) }.split(separator: ":", omittingEmptySubsequences: false)[0]
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        return labels.count > 1 && labels.last!.count > 1 && labels.last!.allSatisfy(\.isLetter)
            && labels.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" } }
    }

    /// How far back `isTagInAddress` looks for where an address starts.
    private static let longestAddress = 2_048

    private static func endsAddress(_ scalar: Unicode.Scalar) -> Bool {
        if scalar.isASCII { return scalar.properties.isWhitespace || "\"<>".unicodeScalars.contains(scalar) }
        return !scalar.properties.isAlphabetic && scalar.properties.numericType == nil
    }

    private static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isAlphabetic || scalar.properties.numericType != nil || scalar == "_"
    }
}
