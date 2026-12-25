import Foundation

/// The smaller copy Bluesky keeps of an author's picture. Its posts name the
/// picture at 1000 by 1000 pixels, many times what a row draws. The smaller
/// one is what Bluesky's own app shows beside a post; its size isn't
/// published, so only a picture drawn small uses it, and a picture without
/// one is read at the address the post gave (`MediaResolver.avatar`).
enum BlueskyPicture {
    private static let full = "https://cdn.bsky.app/img/avatar/plain/"
    private static let thumbnail = "https://cdn.bsky.app/img/avatar_thumbnail/plain/"
    /// The most pixels the smaller copy is used for: a row's picture at the
    /// usual text sizes. Larger text asks for more, and gets the full one.
    static let largestSmall = 128

    /// The address of the smaller copy of the picture at `url`, drawn at
    /// `pixels`; nil when it isn't a Bluesky author's picture or is drawn
    /// too large for it.
    static func small(_ url: String, pixels: Int) -> String? {
        guard pixels <= largestSmall, url.hasPrefix(full), url.count > full.count else { return nil }
        return thumbnail + url.dropFirst(full.count)
    }
}
