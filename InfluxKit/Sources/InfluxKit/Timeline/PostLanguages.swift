import Synchronization

/// The language of each post near the reader, found once while the app runs.
///
/// Finding one takes about a millisecond on a phone. A timeline holds ten
/// thousand posts, so it can't wait for all of them: a launch showed only
/// its opening window for ten seconds, without the new posts its unread
/// count spoke of, and began again whenever the reader scrolled meanwhile (#690). So a
/// timeline waits only for the posts within `near` of the reader. Those
/// within `wide` are found after it shows, for the reader to scroll into,
/// and any further away show their original until the reader gets there.
public final class PostLanguages: Sendable {
    /// Rows either side of the reader, and at the newest end, whose
    /// language is found before they show: a few screens.
    public static let near = 60
    /// Rows either side of the reader found in the background.
    public static let wide = 400
    /// The most posts remembered. Past it the memory starts again, so a
    /// long session can't keep the text of posts long gone.
    static let limit = 8_000

    private let detect: @Sendable (TranslatedText) -> String?
    /// Nil for a post whose language isn't certain.
    private let found = Mutex<[TranslatedText: String?]>([:])

    /// `detect` names a text's language, or nil when it isn't certain.
    public init(detect: @escaping @Sendable (TranslatedText) -> String?) {
        self.detect = detect
    }

    /// The text's language, found now if it wasn't already.
    func language(of text: TranslatedText) -> String? {
        if let known = found.withLock({ $0[text] }) { return known }
        let language = detect(text)
        found.withLock {
            if $0.count >= Self.limit { $0.removeAll(keepingCapacity: true) }
            $0.updateValue(language, forKey: text)
        }
        return language
    }

    /// Each of `rows` with what it offers to translate, before it is
    /// measured. `saved` holds the answers already in the store and
    /// `previous` the rows shown until now, whose offers a row out of reach
    /// keeps. `reader` is the merge key of the row at the top of the
    /// screen; without one the reader is at the newest rows.
    public func offers(in rows: [TimelineRow], saved: [Int64: [Bool: ReadingTranslation]], previous: [TimelineRow] = [],
                       reader: String?, target: String, never: Set<String>) -> [TimelineRow] {
        let old = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let near = Self.reach(Self.near, from: reader, in: rows), wide = Self.reach(Self.wide, from: reader, in: rows)
        var offered = rows
        for index in rows.indices {
            let row = rows[index], earlier = old[row.id]
            for quote in [false, true] {
                let prior = earlier?[translatingQuote: quote]
                var value: ReadingTranslation?
                if let answer = saved[row.id]?[quote] {
                    if !never.contains(answer.source) {
                        value = prior?.mode == .original && prior?.answer == answer.answer ? prior : answer
                    }
                } else if let text = row.translationInput(quote: quote) {
                    if near.contains(where: { $0.contains(index) }) {
                        value = offer(language(of: text), target: target, never: never)
                    } else if wide.contains(where: { $0.contains(index) }), let known = found.withLock({ $0[text] }) {
                        value = offer(known, target: target, never: never)
                    } else if let prior, prior.mode == .waiting, prior.answer == nil,
                              earlier?.translationInput(quote: quote) == text {
                        value = prior
                    }
                }
                offered[index][translatingQuote: quote] = value
            }
        }
        return offered
    }

    /// Finds the languages of the rows the reader may scroll into next.
    /// True when one of them has something to offer that `rows` doesn't
    /// show yet. Stops when its task is cancelled, keeping what it found.
    public func lookAhead(in rows: [TimelineRow], reader: String?, target: String, never: Set<String>) -> Bool {
        var foundMore = false
        for index in Self.reach(Self.wide, from: reader, in: rows).joined() {
            for quote in [false, true] {
                if Task.isCancelled { return foundMore }
                guard let text = rows[index].translationInput(quote: quote),
                      offer(language(of: text), target: target, never: never) != nil else { continue }
                if rows[index][translatingQuote: quote] == nil { foundMore = true }
            }
        }
        return foundMore
    }

    private func offer(_ language: String?, target: String, never: Set<String>) -> ReadingTranslation? {
        guard let language, language != target, !never.contains(language) else { return nil }
        return ReadingTranslation(source: language, target: target)
    }

    /// The rows within `distance` of the reader, and as many at the newest
    /// end, where new posts arrive and Jump to Newest goes. Nearest first.
    /// All of a timeline as short as its opening window.
    private static func reach(_ distance: Int, from reader: String?, in rows: [TimelineRow]) -> [Range<Int>] {
        guard rows.count > distance * 2 + 1 else { return [0..<rows.count] }
        let newest = max(0, rows.count - distance)..<rows.count
        guard let reader, let index = rows.firstIndex(where: { $0.mergeKey == reader }) else { return [newest] }
        let around = max(0, index - distance)..<min(rows.count, index + distance + 1)
        return [around, max(around.upperBound, newest.lowerBound)..<rows.count]
    }
}
