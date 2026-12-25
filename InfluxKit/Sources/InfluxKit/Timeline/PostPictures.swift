/// A post's pictures, in the post's order, and which of them the reader
/// opened. Videos and gifs aren't among them: those play in the player.
public struct PostPictures: Hashable, Sendable, Identifiable {
    public let all: [Item.Media]
    /// The opened picture's place in `all`.
    public let opened: Int

    public var id: Self { self }

    /// Nil when what is at `index` in the post's `media` isn't a picture.
    /// The place says which one it is, since a post can hold the same
    /// picture twice.
    public init?(in media: [Item.Media], openedAt index: Int) {
        guard media.indices.contains(index), media[index].kind == .image else { return nil }
        all = media.filter { $0.kind == .image }
        opened = media[..<index].count { $0.kind == .image }
    }
}
