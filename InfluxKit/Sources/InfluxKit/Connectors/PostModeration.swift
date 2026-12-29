import Foundation

/// Signed-in connectors whose service takes reports, and mutes and blocks
/// people (ADR 0064). Each acts on the post's author, never on whoever
/// boosted it.
public protocol ModerationConnector: Connector {
    /// Who reads a report, as the reader knows them: "Bluesky", or the name
    /// of their Mastodon server.
    var moderators: String { get }
    func report(_ item: ItemReference, reason: ReportReason, note: String) async throws
    func mute(authorOf item: ItemReference) async throws
    func block(authorOf item: ItemReference) async throws
}

/// What is wrong with a reported post.
public enum ReportReason: String, CaseIterable, Sendable {
    case spam, harassment, adult, illegal, other

    public var title: String {
        switch self {
        case .spam: "Spam"
        case .harassment: "Harassment or hate"
        case .adult: "Adult content"
        case .illegal: "Illegal or dangerous"
        case .other: "Something else"
        }
    }

    /// The longest note sent, which every service here takes.
    public static let noteLimit = 500

    /// The reason in words, then what the reader wrote.
    func comment(with note: String) -> String {
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.noteLimit)
        return note.isEmpty ? title : "\(title): \(note)"
    }
}

extension ContentFilter {
    /// Hides everything an author posts, in every view.
    public static func hiding(author handle: String) -> ContentFilter {
        ContentFilter(pattern: handle.trimmingCharacters(in: .whitespacesAndNewlines), match: .author)
    }
}

extension InfluxStore {
    /// Hides the author's posts on every device, those already here
    /// included. Switches an author's own filter back on rather than add a
    /// second one.
    public func hide(author handle: String) async throws {
        guard let name = TimelineFilter.author(handle) else { return }
        var filter = try await filters().first { $0.match == .author && $0.viewID == nil && TimelineFilter.author($0.pattern) == name }
            ?? .hiding(author: handle)
        filter.isEnabled = true
        filter.updatedAt = Date()
        try await save(filter: filter)
    }
}

extension PostThread {
    /// The thread without the posts of authors the reader hid, or quotes of
    /// them. A reply to one of theirs goes with it. The opened post always
    /// stays: the reader asked for it.
    public func hiding(_ filters: [ContentFilter]) -> PostThread {
        let filter = TimelineFilter(filters.filter { $0.match == .author && $0.viewID == nil })
        guard !filter.isEmpty else { return self }
        var thread = self
        thread.ancestors.removeAll { filter.hides(author: $0.authorHandle) }
        var hiddenDepth: Int?
        thread.replies.removeAll { reply in
            if let depth = hiddenDepth, reply.depth > depth { return true }
            hiddenDepth = filter.hides(author: reply.item.authorHandle) ? reply.depth : nil
            return hiddenDepth != nil
        }
        func withoutHiddenQuote(_ item: Item) -> Item {
            guard let quote = item.quote, filter.hides(author: quote.authorHandle) else { return item }
            var item = item
            item.quote = nil
            return item
        }
        thread.ancestors = thread.ancestors.map(withoutHiddenQuote)
        thread.post = withoutHiddenQuote(thread.post)
        thread.replies = thread.replies.map { Reply(item: withoutHiddenQuote($0.item), depth: $0.depth) }
        return thread
    }
}
